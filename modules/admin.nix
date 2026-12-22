{ lib, pkgs, ... }:

# Who administers the box. Options rather than literals in the host file so
# that the name and the keys can come from the private folder (see
# private.example/) and the repository can be published as it is.
{
  options.rig.admin = {
    name = lib.mkOption {
      type = lib.types.str;
      default = "admin";
      description = ''
        Login of the administrator account (wheel, docker). Its console
        password hash is read from /etc/<name>.passwd.
      '';
    };

    sshKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "ssh-ed25519 AAAA... you@laptop" ];
      description = "Public keys allowed to log in as the administrator.";
    };
  };

  options.rig.admin.loginSetAtInstall = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      The way in (an SSH key or a console password) is written to the machine
      by the installer instead of being built into the system. Set by
      installer/target.nix, whose installer refuses to go on without one;
      it switches off the check that rig.admin.sshKeys is not empty.
    '';
  };

  options.rig.homeAssistant.sshKeys = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "ssh-ed25519 AAAA... homeassistant" ];
    description = "Public keys allowed to log in as the unprivileged `ha` account.";
  };

  config.environment.systemPackages = [
    # Installed on every host and installer target.
    # rocmSupport: without librocm_smi64 btop has no way to read an AMD GPU.
    (pkgs.btop.override { rocmSupport = true; })
  ];
}
