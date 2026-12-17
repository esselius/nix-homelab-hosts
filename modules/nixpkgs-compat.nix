{ lib, pkgs, ... }:
{
  # ncurses 6.6 keeps the `linux` terminfo entry under a case-hack directory
  # (`l~nix~case~hack~1`) when the store is case-insensitive, as it is on the
  # macOS host that drives the Linux builder. terminfo.nix links
  # `share/terminfo/l/linux`, so make-initrd-ng fails on that dangling target.
  # Build the single file from whichever layout the builder's store has.
  boot.initrd.systemd.contents."/etc/terminfo/l/linux".source = lib.mkForce (
    pkgs.runCommand "linux-terminfo" { } ''
      if [ -e ${pkgs.ncurses}/share/terminfo/l/linux ]; then
        cp ${pkgs.ncurses}/share/terminfo/l/linux $out
      else
        cp ${pkgs.ncurses}/share/terminfo/l~nix~case~hack~1/linux $out
      fi
    ''
  );
}
