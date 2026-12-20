{ lib, config, ... }:
{
  options.site = {
    sshPublicKey = lib.mkOption {
      type = lib.types.str;
      default = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFMdasDSm/XlOpv15asMENnQ/E9W9rXExBcUAVd/G6Mo";
      description = ''
        Shared SSH public key, authorized for both root and the admin user
        on every host in this flake. Single source of truth so it never
        drifts between host configs.
      '';
    };

    permitRootLogin = lib.mkOption {
      type = lib.types.str;
      default = "no";
      description = ''
        sshd PermitRootLogin setting. Main hosts (rpi5-8gb/rpi5-4gb) keep
        this at "no" - day-to-day access goes through the admin user plus
        passwordless sudo instead. The bootstrap installer overrides this
        to "prohibit-password" (key-only root login), because
        nixos-anywhere hardcodes a requirement for root SSH access on any
        target with system.nixos.variant_id = "installer" (used here to
        skip Raspberry Pi 5's flaky kexec) - there is no flag to override
        this in nixos-anywhere itself. See the `pi5` README ("No kexec /
        root SSH on the installer") for the full explanation.
      '';
    };

    extraPublicKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        # The rex dev VM (dev@peteresselius-dev), so deploys and
        # verification can run from it without the owner's agent being
        # forwarded. Revoke by removing this entry and redeploying.
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEN4e2hQMhpHo9T1cMeoaxkfnlBCP7xCgiVw5NPIap8d dev@peteresselius-dev"
      ];
      description = ''
        Keys authorized in addition to site.sshPublicKey for root and the
        admin user on every host. Keep deliberate and few: each entry is
        permanent root/admin access.
      '';
    };
  };

  config = {
    services.openssh = {
      enable = true;
      settings = {
        PasswordAuthentication = false;
        KbdInteractiveAuthentication = false;
        PermitRootLogin = config.site.permitRootLogin;
      };
    };

    security.sudo.wheelNeedsPassword = false;

    # Purely declarative users (impermanence: no /etc/passwd to persist, and no
    # runtime `passwd`/`useradd` that would be lost on the next boot anyway).
    users.mutableUsers = false;

    users.users.root.openssh.authorizedKeys.keys = [
      config.site.sshPublicKey
    ]
    ++ config.site.extraPublicKeys;

    users.users.admin = {
      isNormalUser = true;
      description = "admin";
      extraGroups = [ "wheel" ];
      openssh.authorizedKeys.keys = [ config.site.sshPublicKey ] ++ config.site.extraPublicKeys;
    };
  };
}
