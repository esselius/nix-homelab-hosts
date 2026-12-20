#!/usr/bin/env bash
# Mock-SSH test harness for scripts/verify-host.sh: drives the verify script
# against a fake `ssh`/`nix` so every check path is exercised without a real
# host (and so the flake check can run it in a sandbox, where there is no nix
# and no network).
#
# Cases:
#   1. happy path with expected-system match        -> OK
#   2. expected-system mismatch                     -> FAIL
#   3. VPN/metrics/DNS disabled in the flake        -> those checks are skipped
set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"

# Fake ssh: the remote command is the last argument; each case answers with a
# canned response. An unmapped remote command exits 255, which the verify
# script reports as a failure - so a check that should have been skipped
# turning up here is caught by case 3. The shebang is prepended separately
# with the resolved bash path: /usr/bin/env does not exist in the Nix sandbox.
mock_ssh_body() {
  cat <<'EOF'
cmd="${*: -1}"
case "$cmd" in
  true) exit 0 ;;
  'systemctl is-system-running 2>/dev/null || true') echo running ;;
  'systemctl --failed --no-legend --plain') exit 0 ;;
  'test -x /run/current-system/bin/switch-to-configuration') exit 0 ;;
  'test -f /boot/extlinux/extlinux.conf') exit 0 ;;
  'test -d /var/log/journal') exit 0 ;;
  'systemctl is-active --quiet incus.service') exit 0 ;;
  'systemctl is-active --quiet wireguard-wg0.service') exit 0 ;;
  'systemctl is-active --quiet unbound.service') exit 0 ;;
  'systemctl is-active --quiet incus-runtime-config.service') exit 0 ;;
  'systemctl is-active --quiet smartd.service') exit 0 ;;
  'sudo -n smartctl -H /dev/nvme0n1 >/dev/null 2>&1') exit 0 ;;
  'incus network show incusbr0 >/dev/null 2>&1') exit 0 ;;
  'incus network show incusbr-vpn >/dev/null 2>&1') exit 0 ;;
  'sudo -n nft list table ip incus-vpn-nat 2>/dev/null | grep -q masquerade') echo 'ip saddr 10.43.0.0/24 masquerade' ;;
  "curl -fsSk --max-time 5 'https://127.0.0.1:9100/1.0/metrics' >/dev/null") echo '# HELP incus_up 1' ;;
  'resolvectl query '\''rpi5-test.int.esselius.dev'\'' >/dev/null') echo 'rpi5-test.int.esselius.dev 300 IN A 192.168.50.80' ;;
  'nixos-version') echo '26.11.20261008.e7439b6' ;;
  'readlink /run/current-system') echo "$MOCK_CURRENT_SYSTEM" ;;
  *) echo "mock ssh: unexpected remote command: $cmd" >&2; exit 255 ;;
esac
EOF
}

# Fake nix: the verify script only evals feature flags and probes the cache.
mock_nix_body() {
  cat <<'EOF'
case "$1" in
  eval) printf '%s' "$MOCK_FLAGS" ;;
  store) echo 'store url: mock' ;;
  *) echo "mock nix: unexpected command: $*" >&2; exit 1 ;;
esac
EOF
}

bash_bin="$(command -v bash)"
{
  printf '#!%s\n' "$bash_bin"
  mock_ssh_body
} > "$tmp/bin/ssh"
{
  printf '#!%s\n' "$bash_bin"
  mock_nix_body
} > "$tmp/bin/nix"

chmod +x "$tmp/bin/ssh" "$tmp/bin/nix"

FLAGS_ON='vpn=1 vpnBridge=incusbr-vpn metrics=1 metricsAddress=127.0.0.1:9100 dnsAddress=127.0.0.1:1053 dns=1 zone=int.esselius.dev bootstrap=rpi5-test smartd=1'
FLAGS_OFF='vpn=0 vpnBridge=incusbr-vpn metrics=0 metricsAddress=127.0.0.1:9100 dnsAddress= dns=0 zone=int.esselius.dev bootstrap=rpi5-test smartd=0'
SYSTEM_OK=/nix/store/test-current-system
SYSTEM_OTHER=/nix/store/some-other-generation

run_verify() {
  local flags="$1" expected="$2" rc=0 out
  out="$(
    MOCK_CURRENT_SYSTEM="$SYSTEM_OK" MOCK_FLAGS="$flags" PATH="$tmp/bin:$PATH" \
      bash scripts/verify-host.sh rpi5-test 127.0.0.1 admin "$expected" 2>&1
  )" || rc=$?
  printf '%s\n%s' "$rc" "$out"
}

assert_ok() {
  local result="$1" label="$2" rc out
  rc="${result%%$'\n'*}"
  out="${result#*$'\n'}"
  if [ "$rc" -ne 0 ] || ! grep -q "verify rpi5-test: OK" <<<"$out"; then
    echo "FAIL: $label exited $rc:" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
  echo "  ok: $label"
}

assert_fail() {
  local result="$1" label="$2" needle="$3" rc out
  rc="${result%%$'\n'*}"
  out="${result#*$'\n'}"
  if [ "$rc" -eq 0 ] || ! grep -q "$needle" <<<"$out"; then
    echo "FAIL: $label (expected rc!=0 and '$needle'), got rc=$rc:" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
  echo "  ok: $label"
}

echo "verify-host mock tests:"

# 1. Everything enabled and generation matches.
assert_ok "$(run_verify "$FLAGS_ON" "$SYSTEM_OK")" "happy path with all features enabled"

# 2. A stale/partially switched generation fails even though every service runs.
assert_fail "$(run_verify "$FLAGS_ON" "$SYSTEM_OTHER")" "stale generation detected" "current generation is"

# 3. Features disabled by config are skipped (an unexpected remote command
#    would exit 255 and fail the run above).
assert_ok "$(run_verify "$FLAGS_OFF" "$SYSTEM_OK")" "disabled VPN/metrics/DNS/smartd are skipped"

echo "verify-host mock tests: OK"
