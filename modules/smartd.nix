# SMART monitoring + scheduled self-tests for the NVMe boot/data drive.
#
# There is no RAID here: btrfs scrub (from the pi5 input, monthly on /persist,
# which also covers the incus pool) can only *detect* corruption, and restic
# backups (workload side) restore data. The failing-device runbook
# (docs/failing-device.md) therefore depends on the drive failing loudly and
# early - that is this module's job, together with the node_nvme_* SMART
# metrics from modules/nvme-wear.nix.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Same device modules/scripts/nvme-wear.sh reads; both hosts have a single
  # NVMe (the btrfs root on NVMe layout from the pi5 input).
  device = "/dev/nvme0n1";

  # smartd's default notification path is mail via an MTA, which the hosts do
  # not run. `-M exec` with a "mailer" that feeds the message straight into
  # the journal instead: journald is persistent, and the Alloy agent
  # (modules/monitoring-agent.nix) ships the journal to Loki, where the
  # monitoring workload can alert on it (docs/failing-device.md).
  journalMailer = pkgs.writeShellScript "smartd-journal-mailer" ''
    exec ${pkgs.systemd}/bin/systemd-cat --identifier=smartd --priority=warning
  '';
in
{
  config = {
    services.smartd = {
      enable = true;
      # Only the listed device: DEVICESCAN would also pick up ephemeral
      # devices and fail noisily when it finds none.
      autodetect = false;
      devices = [
        {
          inherit device;
          options = "-d nvme";
        }
      ];
      # `-a` monitors the NVMe health log (critical warning, spare, temperature,
      # percentage used); `-s` schedules a short self-test daily at 02:00 and a
      # long one weekly on Sundays at 04:00 (both local time, UTC here).
      defaults.monitored = "-a -s (S/../.././02|L/../../7/04)";
      notifications = {
        mail = {
          enable = true;
          mailer = journalMailer;
        };
        # Test notification on every smartd startup: proves the journal path
        # end to end after each reboot (one extra journal line per boot).
        test = true;
        # Headless board: wall/x11 have no audience.
        wall.enable = false;
        x11.enable = false;
      };
    };

    # smartctl for ad-hoc checks (scripts/verify-host.sh, runbook).
    environment.systemPackages = [ pkgs.smartmontools ];
  };
}
