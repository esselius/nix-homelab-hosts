# Tiny NixOS rootfs imported into the test VM's incus daemon as the local
# image for the throwaway containers. It is deliberately not a workload guest:
# it only provides systemd, DHCP-capable networking, the handful of tools the
# VM test drives, and a ConditionPathExists-gated unit that mirrors the
# zigbee2mqtt guest's /dev/ttyACM0 gate.
{
  modulesPath,
  lib,
  pkgs,
  ...
}:
{
  imports = [
    "${modulesPath}/virtualisation/lxc-container.nix"
  ];

  system.stateVersion = "26.11";
  networking.hostName = "incus-test-guest";
  networking.useNetworkd = true;
  networking.useDHCP = true;
  networking.dhcpcd.enable = false;
  networking.useHostResolvConf = false;

  services.openssh.enable = lib.mkForce false;

  # Keep the throwaway image small (the VM unpacks a copy per booted
  # container under TCG), mirroring nix-workloads' modules/minimal.nix.
  nixpkgs.flake.setFlakeRegistry = false;
  nixpkgs.flake.setNixPath = false;
  system.installer.channel.enable = false;
  nix.channel.enable = false;
  system.disableInstallerTools = true;
  environment.defaultPackages = lib.mkForce [ ];
  fonts.fontconfig.enable = false;
  programs.fuse.enable = false;
  programs.nano.enable = false;

  documentation.enable = lib.mkForce false;
  documentation.man.enable = lib.mkForce false;
  documentation.nixos.enable = lib.mkForce false;

  environment.systemPackages = [
    pkgs.bash
    pkgs.busybox
    pkgs.coreutils
    pkgs.iproute2
    pkgs.util-linux
  ];

  systemd.services.condition-probe = {
    description = "Probe ConditionPathExists semantics for the unix-char device";
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "/dev/ttyACM0";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      touch /run/condition-probe.ran
    '';
  };
}
