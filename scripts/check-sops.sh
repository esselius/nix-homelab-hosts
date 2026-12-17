#!/usr/bin/env bash
# Check that every host's age recipient is a sops recipient: present in its
# .sops.yaml creation rule and in the plaintext sops metadata of the encrypted
# secrets/<host>.yaml. A host missing from .sops.yaml only fails at boot
# (silent decryption failure, no ACME cert - README "Known risks"), so the
# flake check fails early instead. Usage: check-sops.sh <host>=<recipient> ...
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [ "$#" -eq 0 ]; then
  echo "usage: $0 <host>=<age-recipient> ..." >&2
  exit 2
fi

fail=0
for arg in "$@"; do
  host="${arg%%=*}"
  recipient="${arg#*=}"

  if [ -z "$recipient" ]; then
    echo "FAIL: $host has no age recipient in inventory.nix" >&2
    fail=1
    continue
  fi

  # .sops.yaml creation rules start with "- path_regex:"; select the block for
  # secrets/<host>.yaml (the shared secrets/shared/ rule is not selected, even
  # though it also lists both hosts' recipients).
  rule="$(awk -v pat="secrets/${host}" '
    /- path_regex:/ { inblock = ($0 ~ pat) }
    inblock { print }
  ' "$root/.sops.yaml")"
  if [ -n "$rule" ] && grep -q "$recipient" <<<"$rule"; then
    echo "  ok: $host recipient is in its .sops.yaml creation rule"
  else
    echo "  FAIL: $host recipient missing from its .sops.yaml creation rule" >&2
    fail=1
  fi

  if grep -q "$recipient" "$root/secrets/$host.yaml"; then
    echo "  ok: $host recipient is in secrets/$host.yaml metadata"
  else
    echo "  FAIL: $host recipient missing from secrets/$host.yaml (run 'sops updatekeys secrets/$host.yaml')" >&2
    fail=1
  fi
done

if [ "$fail" -ne 0 ]; then
  echo "sops recipients: FAILED" >&2
  exit 1
fi
echo "sops recipients: OK"
