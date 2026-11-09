# Maintenance notes

Scope: the NixOS host layer for a small incus VM-host pair (`rpi5-8gb`,
`rpi5-4gb`) plus a throwaway `rpi5-bootstrap` installer image. No application
workloads live here - those run as incus instances.

The Pi 5 hardware support, NVMe disko layout, SD boot description,
impermanence/root-wipe, and installer image live in the `pi5` flake input
(`nixos-raspberry-pi-5`). This repo consumes `pi5.nixosModules.sd-boot` (SD
bootloader, btrfs root on NVMe) and `pi5.lib.mkPi5Installer` rather than
reintroducing local copies of those modules. The input is tracked at `main`;
since v0.2.0 it ships modules only: no host/installer configurations and no
`pi5-image` CLI, so `task bootstrap`, `task flash`, and `task install*` drive
`nix build`, `scripts/flash-sd.sh`, and `nixos-anywhere` themselves. The
input's README documents the module options and the manual install flow.

- Prefer small, explicit modules over framework abstractions. `modules/incus/`
  is split by concern; each file contributes to the internal `local.incus.spec`
  and `preseed.nix` is the only place that assembles the preseed value.
  Settings that must be applied without an incus restart go through
  `modules/incus/runtime.nix` (`incus config set`) instead of the preseed.
- Values shared by both permanent hosts (VPN server identity, DNS zone and
  bootstrap records, TLS/monitoring toggles) live in `modules/site.nix` as
  `local.site`, wired in with `mkDefault`.
- Hosts (`hosts/*.nix`) tune only `local.incus.{network,guest,tls,dnsAddress,metrics}`,
  `local.wireguard`, `local.dns`, plus `networking.hostName` / `stateVersion`;
  everything else belongs in `modules/`.
- `modules/storage.nix` adds project-specific persistence via
  `pi5.impermanence.extraDirectories` (`/var/lib/incus`, `/var/lib/unbound`) and
  opts the reference hosts into snapshots. Generic persistence, fstrim, scrub,
  the snapper configuration, and the root reset come from the `pi5` input.
- Bump the `pi5` flake input deliberately (`nix flake update pi5`); a
  `nixos-hardware` bump there can trigger a long local vendor-kernel build.
- This repo documents *why*, not just what: keep the README's decisions ledger,
  "Known risks", and verification status in sync with config changes.
- Issue tracking uses `bd` (beads), initialized under `.beads/` and available in
  the dev shell. Use `bd ready`, `bd create`, `bd show <id>`, `bd update <id>
  --claim`, and `bd close <id>` instead of markdown TODO lists; run `bd prime`
  for the full workflow. `.beads/` config, hooks, and the auto-exported
  `issues.jsonl` snapshot are tracked (commit it with code); the local Dolt
  database is ignored and a fresh clone runs `bd init --from-jsonl`. Do not run
  `bd dolt push` - embedded Dolt hangs against GitHub.
- Run `task fmt` and `nix flake check` before committing. `nix fmt` (and
  `task fmt`) formats the tree via the flake formatter; `nix flake check` covers
  `checks.eval-all`, `checks.fmt`, and `checks.shellcheck`.
- Never commit plaintext secrets. `secrets/<host>.yaml` is the per-host file
  (WireGuard key) and `secrets/shared/` holds cross-host material (GoDaddy ACME
  credentials); both are sops-encrypted. Edit them only inside `nix develop`
  (whose shellHook sets `SOPS_AGE_KEY_CMD`), via
  `task secrets:edit FILE=secrets/<host>.yaml`.
- Deploy with `--target-host` only; no `--build-host` needed on the normal path
  (Nix builds via the configured aarch64-linux builder):
  `nixos-rebuild switch --flake .#rpi5-8gb --target-host admin@<ip> --sudo`.
  `task deploy` probes the exact toplevel in Cachix; on a miss it adds
  `--build-host <target>` to build on the host itself.
- Host addresses live in `inventory.nix`; resolve them with
  `scripts/host-ip.sh <host>` (the Taskfile does). Never add another independent
  IP default. `task deploy` refuses a dirty worktree (`ALLOW_DIRTY=1` overrides),
  runs `nix flake check`, and then `scripts/verify-host.sh`; a failed verify
  fails the deploy (`AUTO_ROLLBACK=1` reverts, or use `task rollback`).
  Destructive tasks require `CONFIRM=WIPE|MOUNT|FLASH`. The
  `bootstrap`/`flash`/`install`/`install:mount` tasks replace the retired
  `pi5-image` CLI (`nix build .#images.rpi5-bootstrap` + `zstd -dc`,
  `scripts/flash-sd.sh`, `nixos-anywhere`); keep the task-level CONFIRM gates,
  and keep the flash script's whole-disk/internal-disk guards.
- CI (`.github/workflows/ci.yml`) runs `nix flake check` on `macos-14` and a
  native `ubuntu-24.04-arm` runner; the latter exercises
  `checks.aarch64-linux`. Keep both platform check sets in sync via `mkChecks`.
