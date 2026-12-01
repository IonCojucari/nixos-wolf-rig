{ config, lib, pkgs, ... }:

# Wolf's Steam app on wolf-steam-mesa:latest: ghcr.io/games-on-whales/steam:edge
# with the kisak-mesa PPA's current Mesa (32- and 64-bit, Vulkan and OpenGL)
# in place of Ubuntu 25.04's 25.0.7, an early driver for RDNA4 cards (the
# RX 9070 XT: descriptor heaps of 1,000,000 where some recent games need
# 1,245,184, 1.4 GB less card budget). The image is built from the Dockerfile
# in rig.wolf.steamMesa.dir by its update.sh, which a daily timer runs: it
# rebuilds when the base image or the PPA's Mesa changed, and keeps the image
# before as wolf-steam-mesa:previous.
#
# Roll back: `docker tag wolf-steam-mesa:previous wolf-steam-mesa:latest`
# (next session), or rig.wolf.steamMesa.enable = false (stock image).
# enable, dir and user go in the private rig.toml ([rig.wolf.steamMesa]).

let
  cfg = config.rig.wolf.steamMesa;
  wolf = config.rig.wolf;
  stock = "ghcr.io/games-on-whales/steam:edge";
  image = "wolf-steam-mesa:latest";
in
{
  options.rig.wolf.steamMesa = {
    enable = lib.mkEnableOption "Wolf's Steam app on an image with the kisak-mesa PPA's Mesa";
    dir = lib.mkOption {
      type = lib.types.str;
      example = "/home/admin/steam-mesa";
      description = "Where the Dockerfile and update.sh are (set it in the private rig.toml).";
    };
    user = lib.mkOption {
      type = lib.types.str;
      example = "admin";
      description = "Who runs update.sh, a member of the docker group (set it in the private rig.toml).";
    };
  };

  config = lib.mkIf (wolf.enable && cfg.enable) {
    systemd.services = {
      # Like the other edits of Wolf's config.toml (wolf.nix): only while Wolf
      # is stopped, before each start, after the others (each rewrites the file).
      wolf-steam-mesa-image = {
        description = "Point Wolf's Steam app at ${image} (or the stock image if it is missing)";
        wantedBy = [ "multi-user.target" ];
        before = [ "docker-wolf.service" ];
        after = [ "local-fs.target" "docker.service" "wolf-config.service" "wolf-av1-padstrip.service" "wolf-steam-library.service" ];
        partOf = [ "docker-wolf.service" ];
        restartIfChanged = false;
        stopIfChanged = false;
        path = [ pkgs.gnused pkgs.docker ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          toml=${wolf.stateDir}/cfg/config.toml
          [ -f "$toml" ] || exit 0
          if docker image inspect ${image} > /dev/null 2>&1; then
            sed -i "s|image = '${stock}'|image = '${image}'|" "$toml"
            echo "wolf-steam-mesa: Steam on ${image}"
          else
            sed -i "s|image = '${image}'|image = '${stock}'|" "$toml"
            echo "wolf-steam-mesa: ${image} missing; Steam on ${stock}"
          fi
        '';
      };

      wolf-steam-mesa-update = {
        description = "Rebuild ${image} if Wolf's Steam image or the kisak-mesa PPA changed";
        after = [ "network-online.target" "docker.service" ];
        wants = [ "network-online.target" ];
        path = [ pkgs.docker pkgs.curl pkgs.gawk pkgs.gnugrep pkgs.coreutils ];
        serviceConfig = {
          Type = "oneshot";
          User = cfg.user;
          ExecStart = "${pkgs.bash}/bin/sh ${cfg.dir}/update.sh";
          Nice = 15;
          CPUWeight = 20;
        };
      };
    };

    systemd.timers.wolf-steam-mesa-update = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 05:30";
        RandomizedDelaySec = "30min";
        Persistent = true;
      };
    };
  };
}
