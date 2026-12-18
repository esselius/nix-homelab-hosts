# Self-contained NixOS VM test for the host-owned incus semantics.
#
# Runs in the inner VM's real incus daemon (dir pool), applies the generated
# workload configs from the pinned nix-workloads flake input, and checks
# profiles, the vpn bridge, volumes/snapshots, devices and resource knobs.
# Deliberately a package, not a flake check: it boots a VM and nested
# containers, so it is slow under TCG on the macOS linux-builder and fast with
# KVM on a Linux builder.
{ nixpkgs, inputs }:
let
  pkgs = nixpkgs.legacyPackages.aarch64-linux;
  lib = pkgs.lib;

  # nix-workloads exposes each terranix configuration through its workload
  # package's passthru; collect them all (homelab and -dev) as files the VM
  # reads. The homelab configs drive the main test; edge-dev supplies the
  # generated proxy device (proxy devices are dev-only).
  workloadConfigs = lib.filterAttrs (
    name: pkg:
    ((pkg.passthru or { }) ? terranixConfig)
    && ((pkg.passthru.terranixConfig.result or { }) ? terraformConfiguration)
  ) inputs.nix-workloads.packages.aarch64-linux;

  configFiles = lib.mapAttrs' (
    name: pkg:
    lib.nameValuePair "incus-test/configs/${name}.tf.json" {
      source = pkg.passthru.terranixConfig.result.terraformConfiguration;
    }
  ) workloadConfigs;

  # Tiny NixOS rootfs imported into the test VM as the local incus image.
  # Assemble the container tarball ourselves instead of using
  # system.build.tarball: make-system-tarball's `chmod +w .` fails in the
  # remote linux-builder's sandbox.
  guestSystem = nixpkgs.lib.nixosSystem {
    system = "aarch64-linux";
    modules = [ ./incus-test-guest.nix ];
  };
  guestToplevel = guestSystem.config.system.build.toplevel;
  guestRootfs =
    pkgs.runCommand "incus-test-guest-rootfs"
      {
        nativeBuildInputs = [
          pkgs.coreutils
          pkgs.gnutar
          pkgs.xz
        ];
        closureInfo = pkgs.closureInfo { rootPaths = [ guestToplevel ]; };
      }
      ''
        set -euo pipefail
        mkdir -p rootfs/nix/store rootfs/sbin rootfs/etc rootfs/proc rootfs/sys rootfs/dev
        while IFS= read -r path; do
          cp -a "$path" "rootfs$path"
        done < "$closureInfo/store-paths"
        cp "$closureInfo/registration" rootfs/nix-path-registration
        ln -s ${guestToplevel}/init rootfs/sbin/init
        cp -L ${guestToplevel}/etc/os-release rootfs/etc/os-release
        tar -C rootfs --hard-dereference --sort=name --mtime='@1' \
          --owner=0 --group=0 --numeric-owner -cJf "$out" .
      '';
  guestMetadata = pkgs.runCommand "incus-test-guest-metadata" { } ''
    mkdir meta
    cat > meta/metadata.yaml <<'EOF'
    architecture: aarch64
    creation_date: 1
    properties:
      description: "incus-config-vm test guest"
      os: "nixos"
      release: "26.11"
    EOF
    ${pkgs.gnutar}/bin/tar -C meta -cJf "$out" metadata.yaml
  '';
in
pkgs.testers.nixosTest {
  name = "incus-config-vm";

  nodes.machine = {
    imports = [
      inputs.sops-nix.nixosModules.sops
      ../modules/incus
      ../modules/nixpkgs-compat.nix
    ];

    networking.hostName = "incus-config-vm";
    system.stateVersion = "26.11";

    # The inner incus pool needs room for the image plus the containers the
    # test boots (the default 2 GiB test disk runs out while unpacking).
    virtualisation.diskSize = 8192;
    virtualisation.memorySize = 2048;

    # Reuse this repo's incus modules unchanged except for the host knobs the
    # ephemeral VM needs: a dir pool, the VPN bridge + macvlan profile enabled,
    # and a small guest memory budget so the profile ceilings are obvious.
    local.incus = {
      storage = {
        driver = "dir";
        source = "/var/lib/incus/storage-pools/default";
      };
      network.vpn.enable = true;
      network.macvlan.enable = true;
      guest = {
        memoryMiB = 1024;
        cpuCount = 2;
        vms = true;
      };
      tls.acme.enable = false;
    };

    # modules/incus adds admin to incus-admin; the host layer's ssh-access.nix
    # normally declares the user. Declare the minimum here without enabling
    # sshd in the test VM.
    users.users.admin = {
      isNormalUser = true;
      extraGroups = [ "wheel" ];
    };

    security.apparmor.enable = lib.mkForce false;

    environment.systemPackages = [
      pkgs.curl
      pkgs.iproute2
      pkgs.jq
      pkgs.python3
      pkgs.util-linux
    ];

    environment.etc = configFiles // {
      "incus-test/apply-workload.py".source = ./apply-workload.py;
      "incus-test/guest-rootfs.tar.xz".source = guestRootfs;
      "incus-test/guest-metadata.tar.xz".source = guestMetadata;
    };
  };

  testScript = builtins.readFile ./incus-config-vm.py;
}
