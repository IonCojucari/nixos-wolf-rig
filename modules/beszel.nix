{ config, pkgs, lib, ... }:

# Beszel system monitoring agent (outbound WebSocket with Universal Token).
#
# The hub URL and SSH public key live in the private rig.toml ([rig.beszel]).
# The Universal Token stays out of /nix/store in an EnvironmentFile on disk
# (default /etc/beszel/token.env, mode 0600, containing `TOKEN=...`).
#
# When the token file is missing on a fresh machine, ConditionPathExists keeps
# the unit cleanly skipped rather than crash-looping against the hub.

let
  cfg = config.rig.beszel;
in
{
  options.rig.beszel = {
    enable = lib.mkEnableOption "Beszel system monitoring agent";

    hubUrl = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "http://192.168.1.50:8090";
      description = "URL of the Beszel Hub for outbound WebSocket registration.";
    };

    key = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "ssh-ed25519 AAAA... beszel";
      description = "SSH public key from the Beszel Hub.";
    };

    tokenFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/beszel/token.env";
      description = "Path to a root-only EnvironmentFile containing TOKEN=...";
    };

    smartmon = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Enable S.M.A.R.T. disk health monitoring via smartmontools.";
    };

    amdGpu = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Grant render/video group access for AMD GPU metrics (amd_sysfs).";
    };

    intelGpu = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Include intel-gpu-tools in the agent PATH for Intel GPU metrics.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.hubUrl != "";
        message = "rig.beszel.hubUrl is empty — set [rig.beszel] hubUrl in the private rig.toml.";
      }
      {
        assertion = cfg.key != "";
        message = "rig.beszel.key is empty — set [rig.beszel] key in the private rig.toml.";
      }
    ];

    services.beszel.agent = {
      enable = true;
      openFirewall = false;
      smartmon.enable = cfg.smartmon;
      environment = {
        HUB_URL = cfg.hubUrl;
        KEY = cfg.key;
      };
      environmentFile = cfg.tokenFile;
      extraPath = lib.optionals cfg.intelGpu [ pkgs.intel-gpu-tools ];
    };

    # Beszel's amd_sysfs collector resolves AMD PCI IDs from this FHS path,
    # which does not exist by default on NixOS.
    systemd.tmpfiles.rules = [
      "d /usr/share/libdrm 0755 root root -"
      "L+ /usr/share/libdrm/amdgpu.ids - - - - ${pkgs.libdrm}/share/libdrm/amdgpu.ids"
    ];

    systemd.services.beszel-agent = {
      unitConfig.ConditionPathExists = cfg.tokenFile;
      serviceConfig.SupplementaryGroups =
        lib.optionals (cfg.amdGpu || cfg.intelGpu) [ "render" "video" ];
    };
  };
}
