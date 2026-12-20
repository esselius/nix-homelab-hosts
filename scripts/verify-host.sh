#!/usr/bin/env bash
# Post-deploy smoke test for a running host.
# Usage: scripts/verify-host.sh <host> <target> [admin] [expected-system]
#
# <target> is the ssh destination ("[user@]host-or-ip"); callers normally pass
# the host name so the operator's ~/.ssh/config carries the key settings - see
# Taskfile.yml ("never dial the raw IP").
#
# `expected-system` (the flake's `config.system.build.toplevel.outPath`) makes
# the script fail on a stale or partially activated generation, not just an
# incomplete closure. `task deploy`/`task verify` pass it; `task rollback`
# cannot (the previous generation is only known on the target), so it omits it.
#
# Per-host features (VPN bridge, Incus metrics, host DNS) are read from the
# flake with `nix eval`; conditional checks run only where the host enables
# them. When the flake cannot be evaluated (e.g. no repo on $PATH of the caller),
# they are skipped with a warning.
#
# Cache reachability is deliberately warn-only: deploys have their own
# substitute chain (Cachix -> Attic -> on-target build, see README "Update +
# rollback"), so an unreachable cache must not fail an otherwise-good host.
# Set CACHE_STRICT=1 to make it fatal instead.
set -euo pipefail

host="${1:?usage: $0 <host> <target> [admin] [expected-system]}"
target="${2:?usage: $0 <host> <target> [admin] [expected-system]}"
admin="${3:-admin}"
expected_system="${4:-}"
cache_url="${CACHE_URL:-https://cache.int.esselius.dev/homelab}"

# <target> may already include the user ("admin@rpi5-8gb"); only prepend
# $admin when it does not.
case "$target" in
*@*) dest="$target" ;;
*) dest="$admin@$target" ;;
esac

ssh_cmd=(ssh -o BatchMode=yes -o ConnectTimeout=5 "$dest")
fail=0

run() {
  "${ssh_cmd[@]}" "$1"
}

ok() {
  printf '  ok: %s\n' "$1"
}

bad() {
  printf '  FAIL: %s\n' "$1" >&2
  fail=1
}

warn() {
  printf '  warn: %s\n' "$1" >&2
}

if ! run true >/dev/null 2>&1; then
  echo "FAIL: cannot ssh to $dest ($host)" >&2
  exit 1
fi

state="$(run 'systemctl is-system-running 2>/dev/null || true' || true)"
case "$state" in
  running) ok "systemd is running" ;;
  *) bad "systemd state is '${state:-unknown}', expected running" ;;
esac

failed="$(run 'systemctl --failed --no-legend --plain' || true)"
if [ -z "$failed" ]; then
  ok "no failed systemd units"
else
  bad "failed systemd units:"
  printf '%s\n' "$failed" | sed 's/^/       /' >&2
fi

if run 'test -x /run/current-system/bin/switch-to-configuration'; then
  ok "current system is a complete NixOS closure"
else
  bad "/run/current-system is not a NixOS system"
fi

# The activated generation must be the one this verify was meant to check: a
# stale or partially switched generation otherwise passes everything above.
if [ -n "$expected_system" ]; then
  current_system="$(run 'readlink /run/current-system' || true)"
  if [ "$current_system" = "$expected_system" ]; then
    ok "current generation matches the deploy target"
  else
    bad "current generation is ${current_system:-unknown}, expected $expected_system"
  fi
fi

if run 'test -f /boot/extlinux/extlinux.conf'; then
  ok "extlinux boot entry present"
else
  bad "/boot/extlinux/extlinux.conf is missing"
fi

if run 'test -d /var/log/journal'; then
  ok "persistent journald directory present"
else
  bad "/var/log/journal is missing (journald is volatile; logs lost on reboot)"
fi

for unit in incus.service wireguard-wg0.service unbound.service; do
  if run "systemctl is-active --quiet $unit"; then
    ok "$unit active"
  else
    bad "$unit is not active"
  fi
done

if run 'incus network show incusbr0 >/dev/null 2>&1'; then
  ok "incusbr0 present"
else
  bad "incus network incusbr0 is missing"
fi

# Feature flags from the flake: "key=value ..." on one line, empty when the
# eval fails (offline, no repo checkout) - then the conditional checks below
# are skipped rather than failed.
flags="$(
  nix eval --raw ".#nixosConfigurations.${host}.config" --apply 'c:
    with builtins; concatStringsSep " " [
      ("vpn=" + toString c.local.incus.network.vpn.enable)
      ("vpnBridge=" + c.local.incus.network.vpn.bridge)
      ("metrics=" + toString c.local.incus.metrics.enable)
      ("metricsAddress=" + c.local.incus.metrics.address)
      ("dnsAddress=" + (if c.local.incus.dnsAddress != null then c.local.incus.dnsAddress else ""))
      ("dns=" + toString c.local.dns.enable)
      ("zone=" + c.local.dns.zone)
      ("bootstrap=" + (head (attrNames c.local.dns.bootstrap)))
      ("smartd=" + toString c.services.smartd.enable)
    ]' 2>/dev/null || true
)"

# Read one key=value out of $flags (empty result when missing).
get_flag() {
  local key="$1" kv
  for kv in $flags; do
    case "$kv" in
      "$key="*) printf '%s' "${kv#*=}" ; return 0 ;;
    esac
  done
  return 1
}

if [ -z "$flags" ]; then
  warn "cannot evaluate the flake; skipping VPN/DNS/metrics checks"
fi

if [ "$(get_flag vpn)" = "1" ]; then
  vpn_bridge="$(get_flag vpnBridge || true)"
  if run "incus network show ${vpn_bridge:-incusbr-vpn} >/dev/null 2>&1"; then
    ok "incus network $vpn_bridge present"
  else
    bad "incus network $vpn_bridge is missing"
  fi
  # The uplink-scoped masquerade is what gives VPN-bridge instances internet
  # egress (see modules/incus/vpn-bridge.nix); a missing table silently drops it.
  # nft reads require root; admin has passwordless sudo.
  if run "sudo -n nft list table ip incus-vpn-nat 2>/dev/null | grep -q masquerade"; then
    ok "VPN bridge masquerade rule present"
  else
    bad "nftables table incus-vpn-nat is missing (VPN bridge has no egress)"
  fi
fi

if [ "$(get_flag metrics)" = "1" ] || [ -n "$(get_flag dnsAddress)" ]; then
  if run "systemctl is-active --quiet incus-runtime-config.service"; then
    ok "incus-runtime-config applied"
  else
    bad "incus-runtime-config.service is not active"
  fi
fi

if [ "$(get_flag metrics)" = "1" ]; then
  metrics_address="$(get_flag metricsAddress || true)"
  # Incus serves /1.0/metrics over HTTPS with its own server certificate (see
  # README "Monitoring" and modules/incus/runtime.nix); the loopback listener
  # is unauthenticated, so skip certificate verification.
  if run "curl -fsSk --max-time 5 'https://${metrics_address:-127.0.0.1:9100}/1.0/metrics' >/dev/null"; then
    ok "Incus metrics endpoint answers on $metrics_address"
  else
    bad "Incus metrics endpoint does not answer on $metrics_address"
  fi
fi

if [ "$(get_flag dns)" = "1" ]; then
  dns_name="$(get_flag bootstrap || true).$(get_flag zone || true)"
  # resolved routes the internal zone to the host's Unbound (modules/dns.nix),
  # so this exercises resolver -> Unbound -> bootstrap record end to end.
  if run "resolvectl query '$dns_name' >/dev/null"; then
    ok "$dns_name resolves through the host resolver"
  else
    bad "$dns_name does not resolve through the host resolver"
  fi
fi

if [ "$(get_flag smartd)" = "1" ]; then
  if run 'systemctl is-active --quiet smartd.service'; then
    ok "smartd active (scheduled NVMe self-tests)"
  else
    bad "smartd is not active"
  fi
  # Same device modules/smartd.nix and the nvme-wear collector read. Needs
  # root (NVMe get-log is privileged); admin has passwordless sudo.
  if run 'sudo -n smartctl -H /dev/nvme0n1 >/dev/null 2>&1'; then
    ok "NVMe SMART health check passes"
  else
    bad "smartctl -H reports an unhealthy or unreadable NVMe"
  fi
fi

if run "nix store info --store '$cache_url' >/dev/null 2>&1"; then
  ok "cache reachable ($cache_url)"
else
  # Warn-only on purpose (see header); CACHE_STRICT=1 makes it fail instead.
  if [ "${CACHE_STRICT:-0}" = 1 ]; then
    bad "cache not reachable ($cache_url) and CACHE_STRICT=1"
  else
    warn "cache not reachable ($cache_url); deploys may fall back"
  fi
fi

printf '  host: %s\n' "$(run 'nixos-version' || echo unknown)"
printf '  current: %s\n' "$(run 'readlink /run/current-system' || echo unknown)"

if [ "$fail" -ne 0 ]; then
  echo "verify $host: FAILED" >&2
  exit 1
fi
echo "verify $host: OK"
