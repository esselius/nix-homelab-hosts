{
  inputs,
  lib,
  ...
}:
let
  # The vendor kernel built by 26.11 is a different derivation from the one in
  # the project caches. Keep the 6.18.50 kernel from the previous pin until the
  # 6.18.65 build is pushed to esselius.cachix.org/Attic.
  kernelPkgs = inputs.nixpkgs-kernel.legacyPackages.aarch64-linux;
  kernel = kernelPkgs.callPackage "${inputs.nixos-hardware-kernel}/raspberry-pi/common/kernel.nix" {
    rpiVersion = 5;
  };
in
{
  boot.kernelPackages = lib.mkForce (kernelPkgs.linuxPackagesFor kernel);

  # Skip the `dtbs-filtered` derivation. The cached kernel's full DTB set is
  # ready, and the filter is only a size optimisation for the firmware
  # partition. This also avoids a read-only leftover from an interrupted
  # builder run.
  hardware.deviceTree.filter = lib.mkForce null;
}
