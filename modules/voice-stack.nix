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

    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ cfg.port ];
    networking.firewall.extraInputRules =
      lib.optionalString (cfg.allowedSources != [ ]) ''
        ip saddr { ${lib.concatStringsSep ", " cfg.allowedSources} } tcp dport ${toString cfg.port} accept
      '';
  };
}
