# Maintenance notes

Scope: the NixOS host layer for a small incus VM-host pair (`rpi5-8gb`,
`rpi5-4gb`) plus a throwaway `rpi5-bootstrap` installer image. No application
workloads live here - those run as incus instances.

The Pi 5 hardware support, NVMe disko layout, SD boot description,
impermanence/root-wipe, and installer flow live in the `pi5` flake input
(`nixos-raspberry-pi-5`, tracked at `main`). This repo consumes
`pi5.nixosModules.sd-boot` (SD bootloader, btrfs root on NVMe) and
`pi5.lib.mkPi5Installer` (for its own `rpi5-bootstrap` image) rather than
reintroducing local copies of those modules. The input is modules-only since
v0.2.0; its README documents the module options and the build/flash/install
flow, which this repo no longer wraps.

- Prefer small, explicit modules over framework abstractions. `modules/incus/`
  is split by concern; each file contributes to the internal `local.incus.spec`
  and `preseed.nix` is the only place that assembles the preseed value.
  Settings that must be applied without an incus restart go through
  `modules/incus/runtime.nix` (`incus config set`) instead of the preseed.
- There are two shared-value namespaces - do not confuse them:
  - `site.*` (`modules/ssh-access.nix`) is the SSH/access policy shared by
    every host *including* the bootstrap installer: `site.sshPublicKey`,
    `site.adminSshPublicKeys`, and `site.permitRootLogin`. Change SSH policy
    here, not in `local.site`.
  - `local.site.*` (`modules/site.nix`) is shared main-host infrastructure
    (VPN server identity, DNS zone and bootstrap records, TLS/monitoring
    toggles), wired into the per-concern modules with `mkDefault`.
- Permanent hosts (`hosts/*.nix`) tune only
  `local.incus.{network,guest,tls,dnsAddress,metrics}`, `local.wireguard`,
  `local.dns`, plus `networking.hostName` / `stateVersion`; everything else
  belongs in `modules/`.
- The `rpi5-bootstrap` installer is *not* under `hosts/`; it is assembled in
  `flake.nix` via `pi5.lib.mkPi5Installer` (plus `extraModules` such as
  `modules/ssh-access.nix` and overrides like
  `site.permitRootLogin = "prohibit-password"` for nixos-anywhere's root-SSH
  requirement on installer variants). Installer-specific settings (getty
  autologin, packages, image layout) come from the `pi5` input's
  `modules/installer.nix` options, so the permanent-host rule above does not
  apply to it.
- `modules/storage.nix` adds project-specific persistence via
  `pi5.impermanence.extraDirectories` (`/var/lib/incus`, `/var/lib/unbound`) and
  opts the reference hosts into snapshots. Generic persistence, fstrim, scrub,
  the snapper configuration, and the root reset come from the `pi5` input.
- `modules/kernel-cached.nix` pins the 6.18.50 vendor kernel/modules from the
  previous 26.11pre pin because the 26.11 kernel is not in a public cache. It
  also disables the device-tree filter. Remove it and the `nixpkgs-kernel` /
  `nixos-hardware-kernel` inputs once the 6.18.65 kernel is cached.
- `modules/nixpkgs-compat.nix` works around the ncurses 6.6 case-hack terminfo
  path when building from the case-insensitive macOS store.
- `tests/incus-config-vm.nix` (`packages.aarch64-linux.incus-config-vm`) is a
  slow NixOS VM test for the incus layer that applies the generated workload
  configs from the pinned `nix-workloads` flake input. It is deliberately a
  package, not a flake check; run it when incus wiring changes. Production
  keeps `local.incus.storage.driver = "btrfs"`; only the test overrides it to
  `dir`.
- Bump the `pi5` flake input deliberately (`nix flake update pi5`); a
  `nixos-hardware` bump there can trigger a long local vendor-kernel build.
- This repo documents *why*, not just what: keep the README's decisions ledger,
  "Known risks", and verification status in sync with config changes.
- Issue tracking uses `bd` (beads), initialized under `.beads/` and available in
  the dev shell. Use `bd ready`, `bd create`, `bd show <id>`, `bd update <id>
  --claim`, and `bd close <id>` instead of markdown TODO lists; run `bd prime`
  for the full workflow. GitHub is the backend: the Dolt remote is this repo
  (`git+https://…`, `sync.remote` in `.beads/config.yaml`), `.beads/`
  config/hooks are tracked, and `issues.jsonl` is retired — sync with
  `bd sync`, and a fresh clone runs `bd bootstrap` (not `bd init
  --from-jsonl`).
- Access-plane direction (LAN VIP, `ext.esselius.dev`, split DNS, ingress, dev
  parity) lives in `docs/access-plane.md` and beads epic `homelab-akq`; keep
  the README "planned" note and the doc in sync, and do not add more per-host
  DNS/bootstrap duplicates while it is being implemented.
- Run `task fmt` and `nix flake check` before committing. `nix fmt` (and
  `task fmt`) formats the tree via the flake formatter; `nix flake check` covers
  `checks.eval-all`, `checks.fmt`, `checks.shellcheck`, `checks.sops-recipients`,
  `checks.verify-host-test`, `checks.invariants` (hosts/*.nix, inventory.nix and
  cidrToNetwork eval invariants) and `checks.docs-paths` (repo paths referenced
  by README.md/AGENTS.md/docs must exist). Cross-module invariants (extraPeers
  needs a fixed listenPort, dns.enable needs coredns/incusPrimary, vpn.dnsZone
  needs dnsAddress, vpn.enable needs WireGuard) are NixOS `assertions` that the
  nixosConfigurations pass of `nix flake check` fails on.
- Never commit plaintext secrets. `secrets/<host>.yaml` is the per-host file
  (WireGuard key) and `secrets/shared/` holds cross-host material (GoDaddy ACME
  credentials); both are sops-encrypted. Edit them only inside `nix develop`
  (whose shellHook sets `SOPS_AGE_KEY_CMD`), via
  `task secrets:edit FILE=secrets/<host>.yaml`.
- Deploy with `--target-host` only; no `--build-host` needed on the normal path
  (Nix builds via the configured aarch64-linux builder), and dial the host
  *name*, not its IP - the alias in `~/.ssh/config` carries the key settings:
  `nixos-rebuild switch --flake .#rpi5-8gb --target-host admin@rpi5-8gb --sudo`.
  (Plain `task deploy` does this for you; `IP=` is only the bootstrap
  override.)
  `task deploy` probes the exact toplevel in Cachix; on a miss it adds
  `--build-host <target>` to build on the host itself.
- Host addresses live in `inventory.nix`; resolve them with
  `scripts/host-ip.sh <host>` (the Taskfile does). Never add another independent
  IP default. `task deploy` refuses a dirty worktree (`ALLOW_DIRTY=1` overrides),
  runs `nix flake check`, and then `scripts/verify-host.sh`; a failed verify
  fails the deploy (`AUTO_ROLLBACK=1` reverts, or use `task rollback`).
  Build/flash/install and the hard/soft reset flows are not wrapped here; use
  the `pi5` input's README.
- CI (`.github/workflows/ci.yml`) runs `nix flake check` on `macos-14` and a
  native `ubuntu-24.04-arm` runner; the latter exercises
  `checks.aarch64-linux`. Keep both platform check sets in sync via `mkChecks`.
