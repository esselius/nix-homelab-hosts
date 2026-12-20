# Failing-device runbook (host NVMe)

Both hosts boot from microSD (bootloader only) and run everything off a single
NVMe (btrfs root + `/persist`, which holds the incus pool). There is **no RAID**:
btrfs scrub can only *detect* corruption, and restic backups (workload side) are
what restore data. This runbook is the host-side half of the failing-device
story - assessment, replacement, re-enrollment and restore - covering the flow
end to end (homelab-7dg.3). The workload side (instances, backups, restore
drills) lives in the `nix-workloads` repo.

## 1. Detection: what fires

| Signal | Where | Source |
| --- | --- | --- |
| `smartd` health alerts | journal, tag `smartd`, priority warning | `services.smartd` (`modules/smartd.nix`); shipped to Loki by the Alloy agent. A `smartd` *test* message is written on every smartd startup, so a silent path shows up immediately after a reboot. |
| Scheduled self-tests | short daily 02:00, long weekly Sunday 04:00 | smartd `-s (S/../.././02\|L/../../7/04)`; results in `smartctl -l selftest` and the `node_nvme_selftest_*` metrics. |
| SMART health metrics | `nvme-wear.prom` → node_exporter textfile → VictoriaMetrics | `modules/scripts/nvme-wear.sh`. NVMe has no pending/reallocated-sector attributes; the equivalents exported are `node_nvme_media_errors_total` (unrecovered media errors), `node_nvme_critical_warning` (bitmask: spare low, thermal, degraded NVM) and `node_nvme_available_spare_percent` vs `node_nvme_available_spare_threshold_percent`. |
| Combined verdict | `node_nvme_smart_healthy` | 0 when any of: critical warning, media errors, spare below threshold, or smartctl's verdict is not passing. |
| btrfs checksum errors | `btrfs scrub status` / workload dashboards | pi5 input's monthly auto-scrub on `/persist` (covers the incus pool as a subvolume). |

Suggested Grafana alert rules to keep in the monitoring workload's
`provision.alerting.rules` (nix-workloads `guests/monitoring`):

- `node_nvme_smart_healthy == 0` - "NVMe unhealthy"
- `node_nvme_selftest_last_result{type="long"} > 0` - self-test reported a problem
- `node_nvme_selftest_last_age_hours{type="long"} > 192` - the weekly long test
  has not run in over 8 days (schedule broken; smartd down or device stuck)
- `absent(node_nvme_selftest_last_result{type="long"})` after the first week -
  a fresh drive that never completed a long test

## 2. Assess

```bash
ssh <host> sudo smartctl -a /dev/nvme0n1       # health log + verdict + error log
ssh <host> sudo smartctl -l selftest /dev/nvme0n1  # last self-test results
ssh <host> sudo btrfs scrub status /persist    # checksum errors since boot
ssh <host> sudo dmesg | grep -i nvme           # controller resets, IO errors
```

Failure modes, in rough order of escalation:

1. **One-off error log entries, no media errors** - watch: metrics go back to
   `node_nvme_smart_healthy 1`, nothing further needed.
2. **Rising `media_errors_total` or a nonzero `critical_warning`** - the flash
   media is failing. No RAID means there is no redundancy to buy time: schedule
   the replacement now, take a manual scrub + backup cycle before it.
3. **Spare capacity at/below threshold or `smart_status.passed == false`** -
   the drive is failing *now*: replace immediately (step 4).

## 3. Replace

1. `task deploy HOST=<other>` first if any workload should be moved off the
   failing board (both hosts run the same host config, so either can hold the
   workload subnets).
2. Power the board off, swap the NVMe, power on. Keep the microSD: it carries
   the bootloader *and* the `rpi5-bootstrap` installer (SD-boot layout), so no
   re-flash is needed unless boot itself fails - if the SD is also suspect, the
   pi5 input's README covers flashing it again ("Recovery" section).
3. Install to the new NVMe over the network with nixos-anywhere from the pi5
   input's README (step 3, hard reset: disko destroys and recreates the NVMe).
   The host configuration is not restored from anywhere - it is rebuilt from
   this flake.
4. Redeploy the real host config: `task deploy HOST=<host>`.

## 4. Re-enroll

The new board has a new SSH host key, which the sops/age recipients are derived
from (this is also where the WireGuard private key lives):

1. Derive the new age recipient:
   `ssh admin@<host> sudo cat /etc/ssh/ssh_host_ed25519_key.pub | ssh-to-age`
2. Replace the old recipient in `.sops.yaml` (the host's creation rule) and
   `inventory.nix` (`<host>.age`).
3. Re-encrypt and rotate secrets:
   `task secrets:updatekeys FILE=secrets/<host>.yaml`, then
   `task secrets:edit FILE=secrets/<host>.yaml` to write a **fresh** WireGuard
   private key (assume the old one is lost with the drive; also update the
   peer entry on the other host and on the router).
4. Commit. The `sops-recipients` flake check fails early if a recipient is
   missed, and `checks.invariants` fails if `inventory.nix` is inconsistent.

## 5. Recreate workloads and restore

The instances (and their btrfs volumes) died with the old NVMe. The
`nix-workloads` repo rebuilds them declaratively and holds the backup policy:

1. `task provision-all` in `nix-workloads` (or per guest: `task up -- <guest>`,
   `task cache-push`, first deploy) - recreates volumes and instances.
2. Restore guest data from restic (`rest:http://backup.<domain>/<hostname>`,
   daily snapshots; the backup guest itself may need its restic repo restored
   from its own volume snapshot first - see the nix-workloads README).
   Run the restore drill afterwards: `task restore-test` (or
   `RUN_RESTORE_TEST=1` in CI).
3. Not restorable (accepted losses): host snapper snapshots, journald history,
   the Unbound zonefile cache - all lived on the dead NVMe and regenerate or
   age out. Guest **root filesystems** are also disposable: NixOS configs are
   declarative, only the volumes restic protects hold state.

## 6. Verify

```bash
task verify HOST=<host>                    # generation, services, incus, SMART health
ssh <host> systemctl list-timers --no-pager | grep -i smartd  # n/a: smartd is a daemon,
# so check the journal instead:
ssh <host> journalctl -t smartd -n 20      # schedule lines + (test) notification path
ssh <host> cat /run/node_exporter/textfile/nvme-wear.prom | grep -E 'healthy|selftest'
```

`node_nvme_smart_healthy` returns to 1, the self-test schedule appears in the
journal ("next scheduled self test"), and after the first nightly short test
`node_nvme_selftest_last_result{type="short"}` shows 0 in VictoriaMetrics.
