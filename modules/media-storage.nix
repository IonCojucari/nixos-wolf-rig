{ config, lib, ... }:

# NFSv4-only media storage server for Home Assistant (Jellyfin / *arr / qBittorrent).
#
# Exports a single directory tree (default /srv/media) with movies/, tv/ and
# downloads/ subdirectories so downloads and media libraries live on the same
# filesystem — preserving instant zero-copy hardlinks and atomic moves over NFS.
#
# Uses NFSv4 over TCP port 2049 exclusively (no NFSv3/UDP/rpcbind ports) and
# restricts access in nftables to rig.mediaStorage.allowedClients (defaults to
# rig.lanCidrs; narrow to a single host CIDR in private rig.toml if desired).

let
  cfg = config.rig.mediaStorage;
  squash = if cfg.rootSquash then "root_squash" else "no_root_squash";
  exportOpts = "rw,sync,no_subtree_check,${squash},insecure";
in
{
  imports = [ ./lan.nix ];

  options.rig.mediaStorage = {
    enable = lib.mkEnableOption "NFSv4 media storage server for Home Assistant / Jellyfin / *arr";

    path = lib.mkOption {
      type = lib.types.str;
      default = "/srv/media";
      description = "Host directory exported over NFSv4.";
    };

    subdirs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "movies" "tv" "downloads" ];
      description = "Subdirectories created automatically under rig.mediaStorage.path.";
    };

    allowedClients = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = config.rig.lanCidrs;
      description = ''
        Client IPs or CIDRs allowed both in /etc/exports and in the nftables
        firewall on TCP port 2049. Defaults to rig.lanCidrs; set to a single
        host CIDR (e.g. [ "192.168.1.50/32" ]) in private rig.toml to lock down
        access to Home Assistant only.
      '';
    };

    rootSquash = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to enable root_squash on the export. Defaults to false
        (no_root_squash) because Home Assistant OS add-ons (Jellyfin, Radarr,
        Sonarr, qBittorrent) access /share mounts as UID/GID 0.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.hasPrefix "/" cfg.path;
        message = "rig.mediaStorage.path must be an absolute path.";
      }
      {
        assertion = cfg.allowedClients != [ ];
        message = "rig.mediaStorage.allowedClients is empty — set at least one CIDR/IP or keep the rig.lanCidrs default.";
      }
    ];

    systemd.tmpfiles.rules =
      [ "d ${cfg.path} 0775 root root -" ]
      ++ map (sub: "d ${cfg.path}/${sub} 0775 root root -") cfg.subdirs;

    services.nfs.settings.nfsd = {
      udp = false;
      vers3 = false;
      vers4 = true;
      "vers4.1" = true;
      "vers4.2" = true;
    };

    services.nfs.server = {
      enable = true;
      createMountPoints = true;
      exports = ''
        ${cfg.path} ${lib.concatMapStringsSep " " (c: "${c}(${exportOpts})") cfg.allowedClients}
      '';
    };

    # Ensure tmpfiles creates the export directory before nfs-server exports it.
    systemd.services.nfs-server = {
      after = [ "systemd-tmpfiles-setup.service" ];
      requires = [ "systemd-tmpfiles-setup.service" ];
    };

    networking.firewall.extraInputRules =
      lib.optionalString (cfg.allowedClients != [ ]) ''
        ip saddr { ${lib.concatStringsSep ", " cfg.allowedClients} } tcp dport 2049 accept
      '';
  };
}
