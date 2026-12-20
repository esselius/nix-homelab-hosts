{
  description = "NixOS Raspberry Pi 5 incus VM hosts, impermanence on NVMe, SD boot for bootloader";

  nixConfig = {
    extra-substituters = [ "https://esselius.cachix.org" ];
    extra-trusted-public-keys = [
      "esselius.cachix.org-1:h6FQzpdflxdZfnnL0caV88xt5K5sNzgO0VIHQthTymA="
    ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

    # The 6.18.65 vendor kernel that 26.11 builds is not in a public binary
    # cache, so switching to it means a long local `linux-rpi` compile. Reuse
    # the 6.18.50 kernel from the previous pin instead: its kernel and modules
    # are already in esselius.cachix.org and Attic. Remove these two inputs
    # (and modules/kernel-cached.nix) once the newer kernel is cached.
    nixpkgs-kernel.url = "github:NixOS/nixpkgs/e7439b6b14ad3cc35d05608ebca9bce01a25f5f8";
    nixos-hardware-kernel = {
      url = "github:NixOS/nixos-hardware/4bc63156b109ee7b4103e3ec30565c8c92bde435";
      flake = false;
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Raspberry Pi 5 hardware, NVMe disk layout, SD boot, impermanence, and
    # the installer flow live in this reusable flake. It tracks `main`; since
    # v0.2.0 it ships modules only: no host/installer configurations and no
    # imaging CLI. This repo composes its own installer image
    # (`images.rpi5-bootstrap`) and leaves build/flash/install to the input's
    # README.
    pi5 = {
      url = "github:esselius/nixos-raspberry-pi-5/main";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Generated workload infra configs (terraform/* rendered by terranix) used
    # by the incus-config-vm test package. Pinned like any other input so the
    # test sees the workload contract this host layer is checked against.
    nix-workloads = {
      url = "github:esselius/nix-workloads";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      pi5,
      ...
    }@inputs:
    let
      mkHost =
        modules:
        nixpkgs.lib.nixosSystem {
          system = "aarch64-linux";
          specialArgs = { inherit inputs; };
          inherit modules;
        };

      mainHostModules = [
        # `sd-boot` is the stack this pair runs: the microSD carries the
        # firmware and the bootloader, the btrfs root lives on the NVMe. The
        # other full stack (`nvme-boot`) would put firmware + U-Boot + /boot
        # on the NVMe and needs the patched U-Boot from the pi5 input.
        pi5.nixosModules.sd-boot
        # Reuse the cached 6.18.50 vendor kernel; see the inputs above.
        ./modules/kernel-cached.nix
        ./modules/nixpkgs-compat.nix
        ./modules/nix-settings.nix
        ./modules/ssh-access.nix
        ./modules/site.nix
        ./modules/zram.nix
        ./modules/wireguard.nix
        ./modules/dns.nix
        ./modules/incus
        ./modules/sops.nix
        ./modules/monitoring-agent.nix
        ./modules/cgroup-metrics.nix
        ./modules/nvme-wear.nix
        # SMART daemon: scheduled NVMe self-tests + journal alerting (the
        # metrics half lives in nvme-wear above).
        ./modules/smartd.nix
        # chrony instead of the pi5-pinned timesyncd (see the module header).
        ./modules/timesync.nix
        ./modules/chrony-metrics.nix
        ./modules/nix-cache.nix
        ./modules/pki.nix
        # Project-specific persistence additions only; the Pi 5 boot/storage
        # layer (root reset, fstrim, scrub, snapper) comes from pi5.
        ./modules/storage.nix
      ];
      mkDevShell =
        pkgs:
        pkgs.mkShell {
          packages = [
            # Deploy/ops entry points: `task deploy/verify/rollback/cache-push`
            # drives nixos-rebuild + zstd from this shell, so agents do not rely
            # on a user profile (AGENTS.md/README tell agents to run task).
            pkgs.go-task
            pkgs.nixos-rebuild
            pkgs.zstd
            # Ad-hoc checks: the same linters the flake checks run.
            pkgs.shellcheck
            pkgs.nixfmt
            pkgs.fd
            # incus-lts.client builds on linux and darwin, so the CLI can drive
            # the Pis over the remote API from either.
            pkgs.incus-lts.client
            # Secrets workflow: edit/rotate secrets/<host>.yaml and secrets/shared/.
            pkgs.sops
            pkgs.age
            # Convert each Pi's SSH host key into an age recipient.
            pkgs.ssh-to-age
            # Derive/verify WireGuard public keys (`wg pubkey`) and inspect peers.
            pkgs.wireguard-tools
            # Push host closures to the caches (`task cache-push`): the external
            # Cachix fallback and the local Attic workload.
            pkgs.cachix
            pkgs.attic-client
            # Issue tracking lives in .beads/ (see README "Issue tracking").
            pkgs.beads
          ];

          # sops 3.13.3 does not read ~/.ssh/id_ed25519 directly (its SSH
          # fallback is ~/.ssh/id_rsa only), so derive a native age identity
          # from the on-disk SSH key on the fly. $HOME is expanded here at
          # shell entry (the command is exec'd without a shell by sops).
          shellHook = ''
            export SOPS_AGE_KEY_CMD="ssh-to-age -private-key -i $HOME/.ssh/id_ed25519"
          '';
        };

      mkFormatter =
        pkgs:
        pkgs.writeShellApplication {
          name = "fmt-nix-homelab-hosts";
          runtimeInputs = [
            pkgs.fd
            pkgs.nixfmt
          ];
          text = ''
            if [ "$#" -eq 0 ]; then
              fd --extension nix --exec nixfmt {}
            elif [ "$1" = "--check" ]; then
              fd --extension nix --exec nixfmt --check {}
            else
              nixfmt "$@"
            fi
          '';
        };
    in
    {
      nixosConfigurations = {
        rpi5-8gb = mkHost (mainHostModules ++ [ ./hosts/rpi5-8gb.nix ]);
        rpi5-4gb = mkHost (mainHostModules ++ [ ./hosts/rpi5-4gb.nix ]);

        rpi5-bootstrap = pi5.lib.mkPi5Installer {
          hostName = "rpi5-bootstrap";
          specialArgs = { inherit inputs; };
          # ssh-access.nix supplies the root/admin keys from site.sshPublicKey.
          extraModules = [
            ./modules/kernel-cached.nix
            ./modules/nixpkgs-compat.nix
            ./modules/nix-settings.nix
            ./modules/ssh-access.nix
            {
              system.stateVersion = "26.05";
              site.permitRootLogin = "prohibit-password";
            }
          ];
        };
      };

      images.rpi5-bootstrap = self.nixosConfigurations."rpi5-bootstrap".config.system.build.sdImage;

      # Slow VM test for the incus layer, deliberately a package rather than a
      # flake check: it boots a VM with nested incus containers (TCG-slow on
      # the macOS linux-builder, fast on KVM). Build on Linux or from macOS
      # via the linux-builder: nix build .#packages.aarch64-linux.incus-config-vm
      packages = {
        aarch64-darwin = { };
        aarch64-linux = {
          incus-config-vm = import ./tests/incus-config-vm.nix { inherit nixpkgs inputs; };
        };
      };

      # The same shell and formatter on both systems: secrets editing (`task
      # secrets:edit`) runs `nix develop`, so a Linux machine driving the Pis
      # needs a shell too - and `nix fmt` must work wherever the repo is edited.
      devShells = {
        aarch64-darwin.default = mkDevShell nixpkgs.legacyPackages.aarch64-darwin;
        aarch64-linux.default = mkDevShell nixpkgs.legacyPackages.aarch64-linux;
      };

      formatter = {
        aarch64-darwin = mkFormatter nixpkgs.legacyPackages.aarch64-darwin;
        aarch64-linux = mkFormatter nixpkgs.legacyPackages.aarch64-linux;
      };

      checks =
        let
          # The same checks on both platforms: eval must not depend on the build
          # platform, and fmt/shellcheck are platform-independent. Linux runners
          # then exercise checks.aarch64-linux instead of silently skipping it.
          mkChecks =
            system:
            let
              pkgs = nixpkgs.legacyPackages.${system};
              hostDrvs =
                map (c: c.config.system.build.toplevel) (builtins.attrValues self.nixosConfigurations)
                ++ [ self.images.rpi5-bootstrap ];
            in
            {
              # Force evaluation of every host's toplevel drvPath (eval, not build):
              # fails here if any host stops evaluating.
              eval-all = builtins.deepSeq (map (d: d.drvPath) hostDrvs) (
                pkgs.runCommand "eval-all" { } ''
                  touch $out
                ''
              );

              # Formatting gate, matching `nix fmt`.
              fmt =
                pkgs.runCommand "fmt-check"
                  {
                    nativeBuildInputs = [
                      pkgs.fd
                      pkgs.nixfmt
                    ];
                    src = self;
                  }
                  ''
                    cd "$src"
                    fd --extension nix --exec nixfmt --check {}
                    touch $out
                  '';

              # A host whose age recipient is missing from .sops.yaml or its
              # secrets/<host>.yaml only fails at boot (silent decryption
              # failure); check inventory.nix against both files instead.
              sops-recipients =
                let
                  inventory = import ./inventory.nix;
                  pairs = nixpkgs.lib.concatStringsSep " " (
                    nixpkgs.lib.mapAttrsToList (host: cfg: "${host}=${cfg.age}") inventory
                  );
                in
                pkgs.runCommand "sops-recipients"
                  {
                    src = self;
                    nativeBuildInputs = [
                      pkgs.gnugrep
                      pkgs.gawk
                    ];
                  }
                  ''
                    cd "$src"
                    ${pkgs.bash}/bin/bash scripts/check-sops.sh ${pairs}
                    touch $out
                  '';

              # scripts/verify-host.sh against a mocked ssh/nix: exercises the
              # generation assertion and the conditional VPN/DNS/metrics checks
              # without a real host (works in a sandbox, no nix needed).
              verify-host-test =
                pkgs.runCommand "verify-host-test"
                  {
                    src = self;
                    nativeBuildInputs = [
                      pkgs.bash
                      pkgs.coreutils
                      pkgs.gnugrep
                    ];
                  }
                  ''
                    cd "$src"
                    ${pkgs.bash}/bin/bash scripts/test-verify-host.sh
                    touch $out
                  '';

              # The hand-written shell (node_exporter textfile collectors) is the
              # one layer `nix fmt` does not cover.
              shellcheck =
                pkgs.runCommand "shellcheck"
                  {
                    nativeBuildInputs = [ pkgs.shellcheck ];
                    src = self;
                  }
                  ''
                    cd "$src"
                    shellcheck modules/scripts/*.sh scripts/*.sh
                    touch $out
                  '';

              # Cross-file invariants, evaluated (not built) so the check stays
              # cheap: every hosts/*.nix is a permanent nixosConfiguration
              # (bootstrap excluded) and every permanent host has an
              # inventory.nix entry, and modules/lib.nix's cidrToNetwork
              # handles the edge cases. Invariants that live inside the module
              # system (extraPeers needs a fixed listenPort, dns.enable needs
              # coredns/incusPrimary, vpn.dnsZone needs dnsAddress, vpn.enable
              # needs WireGuard) are NixOS `assertions`; nixpkgs defers their
              # check to the toplevel's type, which the nixosConfigurations
              # pass of `nix flake check` forces.
              invariants =
                let
                  lib = nixpkgs.lib;
                  sorted = lib.sort (a: b: a < b);
                  fail = what: ok: if ok then true else throw what;
                  cidr = (import ./modules/lib.nix { inherit lib; }).cidrToNetwork;
                  hosts = sorted (lib.attrNames (builtins.removeAttrs self.nixosConfigurations [ "rpi5-bootstrap" ]));
                  hostFiles = sorted (
                    lib.mapAttrsToList (name: _type: lib.removeSuffix ".nix" name) (
                      lib.filterAttrs (name: type: type == "regular" && lib.hasSuffix ".nix" name) (
                        builtins.readDir ./hosts
                      )
                    )
                  );
                  inventory = import ./inventory.nix;
                  inventoryOk = lib.all (host: inventory ? ${host}.ip && inventory ? ${host}.age) (
                    lib.attrNames inventory
                  );
                  results = [
                    (fail "every hosts/*.nix must be a permanent nixosConfiguration" (hostFiles == hosts))
                    (fail "every permanent host must have an inventory.nix entry" (
                      sorted (lib.attrNames inventory) == hosts
                    ))
                    (fail "every inventory.nix host must set ip and age" inventoryOk)
                    (fail "cidrToNetwork '10.43.1.1/24'" (cidr "10.43.1.1/24" == "10.43.1.0/24"))
                    (fail "cidrToNetwork '0.0.0.0/0'" (cidr "0.0.0.0/0" == "0.0.0.0/0"))
                    (fail "cidrToNetwork '10.6.0.3/32'" (cidr "10.6.0.3/32" == "10.6.0.3/32"))
                    (fail "cidrToNetwork must reject a /33 prefix" (!(builtins.tryEval (cidr "10.0.0.0/33")).success))
                    (fail "cidrToNetwork must reject an out-of-range octet" (
                      !(builtins.tryEval (cidr "999.0.0.1/24")).success
                    ))
                    (fail "cidrToNetwork must reject a bare address" (!(builtins.tryEval (cidr "10.0.0.0")).success))
                  ];
                in
                builtins.deepSeq results (pkgs.runCommand "invariants" { } "touch $out");

              # Docs-path lint (scripts/check-docs.sh): README.md, AGENTS.md and
              # docs/*.md may only reference repo-local paths that exist, so a
              # rename/move fails here instead of leaving stale pointers.
              docs-paths =
                pkgs.runCommand "docs-paths"
                  {
                    src = self;
                    nativeBuildInputs = [
                      pkgs.bash
                      pkgs.coreutils
                      pkgs.gnugrep
                      pkgs.gnused
                    ];
                  }
                  ''
                    cd "$src"
                    ${pkgs.bash}/bin/bash scripts/check-docs.sh
                    touch $out
                  '';
            };
        in
        {
          aarch64-darwin = mkChecks "aarch64-darwin";
          aarch64-linux = mkChecks "aarch64-linux";
        };
    };
}
