{ config, lib, pkgs, ... }:

# The GPU half of a phone voice stack, for a telephone system (Asterisk on
# another machine) that plays a fixed script to callers:
#   - whisper.cpp's HTTP server (`whisper-server`) turns a caller's recorded
#     answer into text;
#   - Ollama reads that text and fills in the script's blanks (what the
#     caller wants, a name, a date, yes or no) as JSON. It never talks to the
#     caller: every sentence the caller hears is a recording.
# Everything else of that stack (the telephone system, the calendar, the
# speech synthesis) runs elsewhere; only what needs the GPU lives here.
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
# Ollama (port 11434, the language model): models in rig.voice.llmModels stay
# loaded OLLAMA_KEEP_ALIVE after the last request, then free the VRAM for
# games. The telephone system sends {"think": false, "format": <JSON schema>};
# the voice assistant of Home Assistant reaches the same model through
# Dentalpin's Copilot (rig.voice.llmDerivedModels).
#
# API:  curl -F file=@answer.wav -F response_format=json http://<rig>:8092/v1/audio/transcriptions
# Any format ffmpeg reads is accepted (--convert); the reply is {"text": ...}.
#
# Parakeet (port 8094): NVIDIA's Parakeet TDT 0.6B v3 on the CPU, same request
# as whisper-server's. On 122 test answers through a phone line (synthetic
# voices, Google FLEURS speakers, a real call) it made half the word errors
# of large-v3-turbo (6.4 % against 12.8 %; 2.7 % against 8.1 % on the real
# call) in 0.3 s instead of 0.8 s. Whisper still writes names better
# (12/15 against 7/15), so the telephone system asks it for names and e-mail
# addresses and Parakeet for everything else (cabinet-dentaire tests/stt).
#   curl -F file=@answer.wav http://<rig>:8094/v1/audio/transcriptions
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

  # Parakeet TDT 0.6B v3, ONNX export of istupakov (full precision: the int8
  # one of sherpa-onnx made three times the errors). onnxruntime refuses
  # weights behind a symlink leaving the model's directory, hence the copy.
  parakeetRev = "8f23f0c03c8761650bdb5b40aaf3e40d2c15f1ce";
  parakeetFile = name: sha256: pkgs.fetchurl {
    url = "https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/resolve/${parakeetRev}/${name}";
    inherit sha256;
    name = "parakeet-${name}";
  };
  parakeetModel = pkgs.runCommand "parakeet-tdt-0.6b-v3-onnx" { } ''
    mkdir $out
    cp ${parakeetFile "config.json" "666903c76b9798caf2c210afd4f6cd60b08a8dbf9800ec8d7a3bc0d2148ac466"} $out/config.json
    cp ${parakeetFile "vocab.txt" "d58544679ea4bc6ac563d1f545eb7d474bd6cfa467f0a6e2c1dc1c7d37e3c35d"} $out/vocab.txt
    cp ${parakeetFile "encoder-model.onnx" "98a74b21b4cc0017c1e7030319a4a96f4a9506e50f0708f3a516d02a77c96bb1"} $out/encoder-model.onnx
    cp ${parakeetFile "encoder-model.onnx.data" "9a22d372c51455c34f13405da2520baefb7125bd16981397561423ed32d24f36"} $out/encoder-model.onnx.data
    cp ${parakeetFile "decoder_joint-model.onnx" "e978ddf6688527182c10fde2eb4b83068421648985ef23f7a86be732be8706c1"} $out/decoder_joint-model.onnx
  '';
  parakeetPython = pkgs.python3.withPackages (ps: [ ps.onnx-asr ps.onnxruntime ps.numpy ]);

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
  # whisper.nix for rig.whisper.vulkanDevice (its options only: rig.whisper
  # itself can stay off), gaming-guard.nix for rig.gamingGuard.busyFlagDir.
  imports = [ ./lan.nix ./whisper.nix ./gaming-guard.nix ];

  options.rig.voice = {
    enable = lib.mkEnableOption "whisper-server and Ollama, speech-to-text and answer analysis over HTTP for a telephone system";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8092;
      description = "Port of whisper-server.";
    };

    parakeetPort = lib.mkOption {
      type = lib.types.port;
      default = 8094;
      description = "Port of the Parakeet speech-to-text server (CPU).";
    };

    signalPort = lib.mkOption {
      type = lib.types.port;
      default = 8093;
      description = "Port of the call start/end signal (stops mining during a call).";
    };

    inferencePath = lib.mkOption {
      type = lib.types.str;
      default = "/v1/audio/transcriptions";
      description = ''
        Path of the transcription endpoint. The OpenAI one by default, so any
        client of OpenAI's speech-to-text API can use it as is.
      '';
    };

    llmPort = lib.mkOption {
      type = lib.types.port;
      default = 11434;
      description = "Port of Ollama.";
    };

    llmModels = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "gemma4:26b-a4b-it-qat" ];
      description = ''
        Ollama models pulled at boot. Gemma 4 26B-A4B (mixture of experts,
        4B active) in its QAT 4-bit build: the telephone system's blanks in
        about 1.2 s, and smart enough to drive an agent with a hundred tools.
        Used through rig.voice.llmDerivedModels below.
      '';
    };

    llmDerivedModels = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          from = lib.mkOption {
            type = lib.types.str;
            description = "Pulled model (in llmModels) the weights come from.";
          };
          numCtx = lib.mkOption {
            type = lib.types.int;
            default = 16384;
            description = "Context length (tokens).";
          };
          temperature = lib.mkOption {
            type = lib.types.float;
            default = 0.3;
            description = "Default temperature (a request can still set its own).";
          };
        };
      });
      default = {
        "gemma4-cabinet" = { from = "gemma4:26b-a4b-it-qat"; };
      };
      description = ''
        Models made at boot from a pulled one: its text weights only (the
        vision projector is left out, 1.1 GB of VRAM saved) with a fixed
        context length. gemma4-cabinet is shared by the telephone system and
        the voice assistant (Dentalpin's Copilot), so one model stays loaded
        for both: with OLLAMA_MAX_LOADED_MODELS = 1, two models would evict
        each other. 16k tokens hold the Copilot's ~6k of tool definitions
        and a conversation; with whisper beside it, it fits the 16 GB card
        entirely.
      '';
    };

    llmPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.ollama-rocm;
      defaultText = lib.literalExpression "pkgs.ollama-rocm";
      description = ''
        Ollama build: ollama-rocm for an AMD card, ollama-cuda for NVIDIA,
        ollama-vulkan for anything else with a Vulkan driver.
      '';
    };

    vulkanDevice = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = config.rig.whisper.vulkanDevice;
      defaultText = lib.literalExpression "config.rig.whisper.vulkanDevice";
      description = "Vulkan device index whisper-server runs on (GGML_VK_VISIBLE_DEVICES); null = the first one.";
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
        Source addresses outside the tailnet allowed to reach whisper-server
        and Ollama: the telephone system's machine. The tailnet (tailscale0) is always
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
        # Mesa keeps its Vulkan shader cache here.
        HOME = "/var/lib/whisper-server";
        XDG_CACHE_HOME = "/var/lib/whisper-server/cache";
      } // lib.optionalAttrs (cfg.vulkanDevice != null) {
        # On wolf-rig Vulkan device 0 is the iGPU; the 9070 XT comes second.
        GGML_VK_VISIBLE_DEVICES = cfg.vulkanDevice;
      };
      serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          (lib.getExe' pkgs.whisper-cpp-vulkan "whisper-server")
          "--model" model
          "--host" "0.0.0.0"
          "--port" (toString cfg.port)
          "--inference-path" cfg.inferencePath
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

    systemd.services.parakeet-server = {
      description = "Parakeet TDT 0.6B v3 speech-to-text server (CPU)";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      serviceConfig = {
        ExecStart = lib.escapeShellArgs [
          (lib.getExe parakeetPython)
          ./parakeet-server.py
          parakeetModel
          (toString cfg.parakeetPort)
        ];
        DynamicUser = true;
        Restart = "on-failure";
        RestartSec = 5;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        NoNewPrivileges = true;
        # The miner is stopped during a call (call signal below); a game stream comes first.
        Nice = 10;
      };
    };

    services.ollama = {
      enable = true;
      package = cfg.llmPackage;
      # The firewall below keeps everyone but cfg.allowedSources out.
      host = "0.0.0.0";
      port = cfg.llmPort;
      loadModels = cfg.llmModels;
      environmentVariables = {
        # Kept in VRAM between calls of a busy morning, freed for games after.
        OLLAMA_KEEP_ALIVE = "30m";
        OLLAMA_MAX_LOADED_MODELS = "1";
        OLLAMA_CONTEXT_LENGTH = "4096";
      };
    };

    # Derived models (rig.voice.llmDerivedModels), remade at each boot from the
    # pulled model's manifest: weights layer only, its chat renderer/parser.
    systemd.services.ollama-derived-models = lib.mkIf (cfg.llmDerivedModels != { }) {
      description = "Ollama models derived from pulled ones";
      wantedBy = [ "multi-user.target" ];
      after = [ "ollama.service" "ollama-model-loader.service" ];
      wants = [ "ollama-model-loader.service" ];
      path = [ pkgs.curl pkgs.jq pkgs.coreutils pkgs.gnugrep ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script =
        let
          api = "http://127.0.0.1:${toString cfg.llmPort}/api";
          one = name: d: ''
            from=${lib.escapeShellArg d.from}
            manifest="${config.services.ollama.models}/manifests/registry.ollama.ai/library/''${from%%:*}/''${from#*:}"
            until [ -f "$manifest" ]; do echo "waiting for $from"; sleep 10; done
            digest=$(jq -r '.layers[] | select(.mediaType == "application/vnd.ollama.image.model") | .digest' "$manifest")
            modelfile=$(curl -sf ${api}/show -d "$(jq -n --arg m "$from" '{model: $m}')" | jq -r .modelfile)
            renderer=$(grep -m1 '^RENDERER ' <<<"$modelfile" | cut -d' ' -f2 || true)
            parser=$(grep -m1 '^PARSER ' <<<"$modelfile" | cut -d' ' -f2 || true)
            jq -n --arg m ${lib.escapeShellArg name} --arg d "$digest" --arg r "$renderer" --arg p "$parser" \
              '{model: $m, files: {"model.gguf": $d}, template: "{{ .Prompt }}", stream: false,
                parameters: {num_ctx: ${toString d.numCtx}, temperature: ${toString d.temperature}, top_k: 64, top_p: 0.95}}
               + (if $r != "" then {renderer: $r} else {} end) + (if $p != "" then {parser: $p} else {} end)' \
              | curl -sf ${api}/create -d @-
            echo
          '';
        in
        ''
          until curl -sf ${api}/version >/dev/null; do sleep 2; done
          ${lib.concatStrings (lib.mapAttrsToList one cfg.llmDerivedModels)}
        '';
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

    networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ cfg.port cfg.parakeetPort cfg.signalPort cfg.llmPort ];
    networking.firewall.extraInputRules =
      lib.optionalString (cfg.allowedSources != [ ]) ''
        ip saddr { ${lib.concatStringsSep ", " cfg.allowedSources} } tcp dport { ${toString cfg.port}, ${toString cfg.parakeetPort}, ${toString cfg.signalPort}, ${toString cfg.llmPort} } accept
      '';
  };
}
