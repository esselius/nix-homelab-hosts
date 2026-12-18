# Publish chrony's clock quality as node_exporter textfile metrics
# (`node_chrony_*`): system-time offset, drift estimate, stratum, source
# reachability. This is the offset/drift monitoring the timesyncd setup never
# had. WireGuard/unbound-style exporters would run a second listener for the
# same data; the textfile collector is the established pattern here.
{ pkgs, lib, ... }:
let
  helpers = import ./lib.nix { inherit lib; };
  script = pkgs.writeShellScript "chrony-metrics" (builtins.readFile ./scripts/chrony-metrics.sh);
in
{
  imports = [
    (helpers.mkTextfileCollector {
      name = "chrony-metrics";
      description = "Publish chrony offset/drift metrics for node_exporter";
      inherit script;
      onBootSec = "45s";
      interval = "1min";
      path = [
        pkgs.coreutils
        pkgs.gawk
        pkgs.gnused
        pkgs.chrony
      ];
    })
  ];
}
