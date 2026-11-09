{ ... }:
{
  # Project-specific state only. The generic Pi 5/NVMe boot and storage layer
  # (root wipe, fstrim, auto-scrub, snapper, machine-id/SSH host keys,
  # /var/lib/nixos, /var/log) comes from pi5.impermanence via
  # pi5.nixosModules.sd-boot.
  pi5.impermanence = {
    # Snapshots are a site policy and the pi5 module leaves them off.
    # The reference hosts keep the original behavior: nightly timeline
    # snapshots of /persist.
    snapshots.enable = true;

    extraDirectories = [
      "/var/lib/incus"
      "/var/lib/unbound"
    ];
  };
}
