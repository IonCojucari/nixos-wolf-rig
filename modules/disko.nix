{ config, lib, ... }:

# Declarative partitioning, shared by every host. Each host names its disks
# in hosts/<name>/disks.nix (rig.disk.*).
#
# Two disks (rig.disk.data set) or one (rig.disk.data = null). Every disk
# named here is erased at install time.
#
# Partition NAMES are load-bearing: disko derives the installed system's
# fileSystems from /dev/disk/by-partlabel/, so the running system never refers
# to device paths. `systemName` defaults to "system" (wolf-rig) and can be set
# to "main" for rigs originally partitioned by nixos-xmrig-flake.

let
  needsDataBinds = config.rig.wolf.enable || config.rig.gitlabRunner.enable || config.rig.disk.data != null;
in
{
  options.rig.disk = {
    system = lib.mkOption {
      type = lib.types.str;
      example = "/dev/disk/by-id/nvme-Samsung_SSD_980_1TB_S000000000000";
      description = ''
        Whole disk for ESP, swap and root. WIPED at install time.
      '';
    };

    systemName = lib.mkOption {
      type = lib.types.str;
      default = "system";
      description = ''
        Disko disk name used in GPT partition labels (disk-<systemName>-ESP,
        disk-<systemName>-swap, disk-<systemName>-root). Must match the
        existing partition labels on an already-installed machine.
      '';
    };

    data = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/dev/disk/by-id/nvme-CT1000P3SSD8_0000000000";
      description = ''
        Whole disk for Docker and Wolf state. WIPED at install time.
        null puts them on the system disk instead (single-disk machine).
      '';
    };

    swapSize = lib.mkOption {
      type = lib.types.str;
      default = "16G";
      description = "Swap partition size.";
    };

    swapRandomEncryption = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Encrypt the swap partition with a random per-boot key.";
    };
  };

  config = {
    assertions = [{
      assertion = !(lib.hasInfix "CHANGEME" config.rig.disk.system)
        && !(lib.hasInfix "CHANGEME" (toString config.rig.disk.data));
      message = "rig.disk: replace the CHANGEME disk paths in hosts/${config.networking.hostName}/disks.nix (ls -l /dev/disk/by-id/ | grep -v part on the target).";
    }];

    disko.devices.disk = {
      ${config.rig.disk.systemName} = {
        device = config.rig.disk.system;
        type = "disk";
        content = {
          type = "gpt";
          partitions = {
            ESP = {
              size = if config.rig.disk.systemName == "main" then "512M" else "1G";
              type = "EF00";
              content = {
                type = "filesystem";
                format = "vfat";
                mountpoint = "/boot";
                mountOptions = [ "umask=0077" ];
              };
            };
            swap = {
              size = config.rig.disk.swapSize;
              content = {
                type = "swap";
                randomEncryption = config.rig.disk.swapRandomEncryption;
              } // lib.optionalAttrs (!config.rig.disk.swapRandomEncryption) {
                discardPolicy = "once";
              };
            };
            root = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/";
              };
            };
          };
        };
      };

    } // lib.optionalAttrs (config.rig.disk.data != null) {
      data = {
        device = config.rig.disk.data;
        type = "disk";
        content = {
          type = "gpt";
          partitions = {
            data = {
              size = "100%";
              content = {
                type = "filesystem";
                format = "ext4";
                mountpoint = "/data";
                mountOptions = [ "defaults" ];
              };
            };
          };
        };
      };
    };

    fileSystems = lib.mkIf needsDataBinds {
      "/var/lib/docker" = {
        device = "/data/docker";
        fsType = "none";
        options = [ "bind" ];
        depends = [ "/data" ];
      };
      "/etc/wolf" = {
        device = "/data/wolf";
        fsType = "none";
        options = [ "bind" ];
        depends = [ "/data" ];
      };
    };

    systemd.tmpfiles.rules = lib.mkIf needsDataBinds [
      "d /data 0755 root root -"
      "d /data/docker 0710 root root -"
      "d /data/wolf 0755 root root -"
    ];
  };
}
