{ config, lib, pkgs, ... }:

# The GPU half of a phone voice stack: whisper.cpp's HTTP server
# (`whisper-server`) on the RX 9070 XT, for a telephone system (Asterisk on
# another machine) that sends it a caller's recorded answer and reads back
# the text. Everything else of that stack (the telephone system, its
# database, the speech synthesis) runs elsewhere; only what needs the GPU
# lives here.
#
# large-v3-turbo rather than large-v3 (what `transcribe` uses): a phone
# answer is a few seconds, the caller is waiting for the reply, and turbo
# decodes several times faster for close to the same accuracy in French.
# The model stays loaded (about 2 GB of VRAM) so a request does not pay for
# loading it.
#
# Not on rig.gamingGuard.busyProcesses: the guard counts sleeping processes
# too, and this server sleeps between requests, so it would keep the miner
# stopped for good.
#
# API:  curl -F file=@answer.wav -F response_format=json http://<rig>:8092/inference
# Any format ffmpeg reads is accepted (--convert); the reply is {"text": ...}.
#
# Call signal (port 8093): the telephone system says when a call starts and
# ends, so the miner is stopped for the whole call (rig.gamingGuard) instead
# of competing with whisper for the CPU: sixteen RandomX threads made the
# voice detector alone take 15 s on a 10 s answer.
#   curl http://<rig>:8093/debut/<call id>    curl http://<rig>:8093/fin/<call id>
# Each call in progress is a file in rig.gamingGuard.busyFlagDir; one that is
# never ended stops counting after rig.gamingGuard.busyFlagMaxAge.
let
  model = pkgs.fetchurl {
    name = "ggml-large-v3-turbo.bin";
    url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin";
    sha256 = "0sdwwblbfy9qjkjjxxvyfn47rx3y6pm1wfdcjfcidsrq9mvhziqz";
  };

  # The same Silero voice-activity detector as modules/whisper.nix: whisper
  # only gets the parts of the recording with speech in them, so the hiss of
  # a phone line is not turned into invented words.
  vadModel = pkgs.fetchurl {
    name = "ggml-silero-v6.2.0.bin";
    url = "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin";
    sha256 = "11v9zgvwkihs750kmdiswd49q7bwvwfm081sk213mdgfhnvnk8ia";
  };

  cfg = config.rig.voice;
  flagDir = config.rig.gamingGuard.busyFlagDir;

  # One connection = one request line, answered and closed (socket-activated,
  # Accept=yes). Nothing but a file name in flagDir comes out of the request.
  callSignal = pkgs.writeShellScript "voice-call-signal" ''
    set -u
    PATH=${lib.makeBinPath [ pkgs.coreutils ]}
    reply() { printf 'HTTP/1.0 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n' "$1"; exit 0; }
    IFS= read -r -t 5 line || exit 0
    # Read the headers too, so closing does not reset an unread connection.
    while IFS= read -r -t 2 h && [ -n "''${h%$'\r'}" ]; do :; done
    set -- $line
    path=''${2:-}
    id=$(printf '%s' "''${path#/*/}" | tr -cd 'A-Za-z0-9._-' | cut -c1-64)
    [ -n "$id" ] || reply "400 Bad Request"
    case "$path" in
      /debut/*) touch ${flagDir}/"appel-$id" ;;
      /fin/*) rm -f ${flagDir}/"appel-$id" ;;
      *) reply "404 Not Found" ;;
    esac
    reply "204 No Content"
  '';
in
{
  imports = [ ./lan.nix ];

  options.rig.voice = {
    enable = lib.mkEnableOption "whisper-server, speech-to-text over HTTP for a telephone system";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8092;
      description = "Port of whisper-server.";
    };

    signalPort = lib.mkOption {
      type = lib.types.port;
      default = 8093;
      description = "Port of the call start/end signal (stops mining during a call).";
    };

    language = lib.mkOption {
      type = lib.types.str;
      default = "fr";
      description = "Language spoken by the callers ('auto' to detect it per request).";
    };

    allowedSources = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = config.rig.lanCidrs;
      defaultText = lib.literalExpression "config.rig.lanCidrs";
      description = ''
        Source addresses outside the tailnet allowed to reach whisper-server:
        the telephone system's machine. The tailnet (tailscale0) is always
        allowed. There is no login: anyone who can reach the port can use it.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.whisper-server = {
      description = "whisper.cpp speech-to-text server (Vulkan)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      # --convert runs ffmpeg on whatever the client sends.
      path = [ pkgs.ffmpeg-headless ];
      environment = {
        # Vulkan device 0 is the iGPU; the 9070 XT comes second.
        GGML_VK_VISIBLE_DEVICES = "1";
        # Mesa keeps its Vulkan shader cache here.
        HOME = "/var/lib/whisper-server";
        XDG_CACHE_HOME = "/var/lib/whisper-server/cache";
      };
      serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          (lib.getExe' pkgs.whisper-cpp-vulkan "whisper-server")
          "--model" model
          "--host" "0.0.0.0"
          "--port" (toString cfg.port)
          "--language" cfg.language
          "--vad"
          "--vad-model" vadModel
          "--convert"
          "--tmp-dir" "/tmp"
          "--threads" "4"
        ];
        DynamicUser = true;
        StateDirectory = "whisper-server";
        WorkingDirectory = "/var/lib/whisper-server";
        # The GPU: /dev/dri/renderD* belongs to `render`.
        SupplementaryGroups = [ "render" "video" ];
        Restart = "on-failure";
        RestartSec = 5;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        NoNewPrivileges = true;
        # A game stream comes first on this GPU.
        Nice = 10;
      };
    };

    systemd.sockets.voice-call-signal = {
      description = "Phone call start/end signal for the gaming guard";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ (toString cfg.signalPort) ];
      socketConfig = {
        Accept = true;
        MaxConnections = 16;
      };
    };
    systemd.services."voice-call-signal@" = {
      description = "Phone call start/end signal";
      serviceConfig = {
        ExecStart = callSignal;
        StandardInput = "socket";
        StandardOutput = "socket";
        StandardError = "journal";
        RuntimeMaxSec = 10;
        # Root only for the flag directory (root-owned); nothing else.
        CapabilityBoundingSet = "";
        PrivateNetwork = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ReadWritePaths = [ flagDir ];
        NoNewPrivileges = true;
      };
    };
    systemd.tmpfiles.rules = [ "d ${flagDir} 0755 root root -" ];

    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ cfg.port cfg.signalPort ];
    networking.firewall.extraInputRules =
      lib.optionalString (cfg.allowedSources != [ ]) ''
        ip saddr { ${lib.concatStringsSep ", " cfg.allowedSources} } tcp dport { ${toString cfg.port}, ${toString cfg.signalPort} } accept
      '';
  };
}
