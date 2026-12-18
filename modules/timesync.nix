# Host time synchronization. Replaces the systemd-timesyncd that the pi5
# input pins (`pi5.timesync`) with chrony:
#
# - explicit, stable upstream sources plus a pool fallback (timesyncd used the
#   default public pool only);
# - a drift estimate that survives reboots via the persisted chronyd state
#   directory, so an unstable network does not reset convergence every boot;
# - offset/drift published as node_chrony_* metrics by
#   `modules/chrony-metrics.nix` (timesyncd has nothing comparable);
# - the option to *serve* time to the incus bridges later, which the
#   offline-mode goal (homelab-r01.9) needs and timesyncd cannot do.
#
# Sources are deliberately public for now: nothing on the LAN serves NTP (the
# router does not, and no workload runs chrony), so "internal source" has
# nothing to point at. When one exists (e.g. the monitoring workload, or the
# hosts themselves once the offline story is designed), replace the fixed
# servers and keep the pool only as fallback. Until then, with the internet
# down chronyd free-runs on the persisted drift estimate: minutes-level error
# grows over days, and a host booted offline starts with an unset clock (the
# Pi 5 has no RTC) that jumps forward on the first good measurement.
{ lib, ... }:
{
  # chronyd owns the clock; drop the pi5-pinned timesyncd and its persisted
  # clock directory. (Enabling chrony also makes the NixOS module force
  # services.timesyncd off.)
  pi5.timesync.enable = false;

  # chronyd keeps its drift/RTC state in /var/lib/chrony; under impermanence
  # the root is reset every boot, so without this every boot starts with no
  # drift estimate.
  pi5.impermanence.extraDirectories = [ "/var/lib/chrony" ];

  services.chrony = {
    enable = true;

    # Two fixed anycast-capable providers instead of a bare pool: stable,
    # independent of the pool lottery, and easy to swap for internal servers
    # later. The fallback pool is only consulted for the missing pieces.
    servers = [
      "time.cloudflare.com"
      "time.google.com"
    ];

    # The Pi 5 has no RTC: after a boot the clock is unset until the first
    # measurement. The module's default step threshold (0.1s, 3 times) slews
    # most boot offsets away slowly; 1.0s steps a minutes-off boot clock
    # immediately on the first good measurements instead.
    makestep.threshold = 1.0;

    # Fallback when the fixed servers are unreachable; chrony prefers the
    # fixed servers, the pool only fills in the quorum.
    extraConfig = ''
      pool 2.nixos.pool.ntp.org iburst maxsources 2
    '';
  };
}
