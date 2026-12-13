{ config, pkgs, lib, ... }:

let
  cfg = config.rig.mqtt;
  power = config.rig.power;

  # Bearer token for the local XMRig API. Not an option here because it is not
  # one in modules/mining.nix either: xmrig-start reads this exact path.
  xmrigToken = "/etc/xmrig/token";

  # Holds the mosquitto client configuration written at start time. Not a
  # systemd RuntimeDirectory=, deliberately: two units need the same file, and
  # a RuntimeDirectory belongs to one unit and is wiped when that unit stops --
  # which is precisely the moment the shutdown announcer still needs it.
  runtimeDir = "/run/rig-mqtt";

  # Everything both scripts below need, and none of it knowable at build time.
  #
  # The password goes into mosquitto's own options file rather than onto the
  # command line. `mosquitto_pub --pw` puts the credential in argv, where any
  # local user reads it out of /proc/<pid>/cmdline for as long as the process
  # lives -- and the agent's subscriber lives forever. mosquitto_pub and
  # mosquitto_sub each read `$XDG_CONFIG_HOME/<their own name>` as a file of
  # `-option value` lines before parsing argv, which is the mechanism upstream
  # documents for exactly this. (Not `-o <file>`: that flag arrived in
  # mosquitto 2.1, and nixos-25.11 ships 2.0.22.)
  setup = ''
    umask 077
    install -d -m 700 ${runtimeDir}

    # The worker name is the hostname, which hosts/miner/default.nix derives
    # from the machine-id at boot -- and therefore the same string XMRig
    # reports to the pool, since modules/mining.nix computes it the same way.
    # The fallback is that module's backstop for the same reason: a rig still
    # answering "localhost" would publish onto a topic every other rig also
    # publishes onto.
    worker=$(cat /proc/sys/kernel/hostname)
    if [ -z "$worker" ] || [ "$worker" = "localhost" ]; then
      worker="miner-$(cut -c1-8 /etc/machine-id)"
    fi
    base="rig/$worker"

    # A file that exists but is empty, which the unit's ConditionPathExists
    # cannot catch. Nothing here is retryable, so exit 0 and let
    # Restart=on-failure leave the unit dead, rather than have it reconnect
    # every ten seconds forever to be rejected every ten seconds forever.
    if [ ! -s ${cfg.passwordFile} ]; then
      echo "rig-mqtt: ${cfg.passwordFile} is empty — not connecting." >&2
      exit 0
    fi

    printf -- '-h %s\n-p %s\n-u %s\n--pw %s\n' \
      ${lib.escapeShellArg cfg.broker} ${toString cfg.port} \
      ${lib.escapeShellArg cfg.username} "$(cat ${cfg.passwordFile})" \
      > ${runtimeDir}/mosquitto_pub
    cp ${runtimeDir}/mosquitto_pub ${runtimeDir}/mosquitto_sub
    export XDG_CONFIG_HOME=${runtimeDir}

    # Every message this rig sends is retained, so the broker holds the current
    # answer for a Home Assistant that restarted since the rig last spoke. It
    # is also what makes a rig's final word -- `shutting-down`, or the will's
    # `offline` -- outlive the machine that said it.
    pub() { ${pkgs.mosquitto}/bin/mosquitto_pub -q 1 -r -t "$1" -m "$2"; }
  '';

  # One retained message describing the whole device, so unregistering a rig
  # means clearing one topic rather than five.
  #
  # `restart` and `sleep` appear only where the rig accepts the verb behind
  # them, which is the rule the SSH probe already followed: rig-power does not
  # even parse the verbs that are switched off, so publishing those buttons
  # would offer Home Assistant a control whose only effect is a journal error.
  #
  # They are decided inside the jq program rather than by
  # assembling this string from pieces in Nix: an indented Nix string has its
  # own indentation stripped, so concatenated fragments come out ragged in the
  # middle of a program where indentation is the only thing making it readable.
  discovery = ''
    ${pkgs.jq}/bin/jq -nc --arg w "$worker" --arg mac "$mac" \
      --arg avty "{{ 'offline' if value in ['offline','shutting-down'] else 'online' }}" \
      --argjson reboot ${lib.boolToString power.allowReboot} \
      --argjson suspend ${lib.boolToString power.allowSuspend} \
      --arg update_repo ${lib.escapeShellArg cfg.updateRepo} '
      # Availability is derived from the state topic, and declared per
      # component rather than once on the device, because exactly one entity
      # must NOT have it: the state sensor. An unavailable entity shows no
      # value, so putting availability on that one would hide the very word --
      # `shutting-down` or `offline` -- that says which kind of gone this is.
      #
      # Everything else does have it: pressing Shutdown on a machine that is
      # already off should be greyed out, not silently published into a topic
      # nobody is reading.
      { avty_t: "rig/\($w)/state", avty_tpl: $avty } as $away
      | {
        dev: { ids: ["rig-\($w)"], name: $w, mf: "XMRig", mdl: "NixOS mining rig",
               cns: (if $mac == "" then [] else [["mac", $mac]] end) },
        o: { name: "rig-mqtt-agent" },
        cmps: ({
          state: { p: "sensor", name: "State", stat_t: "rig/\($w)/state",
                   uniq_id: "rig-\($w)-state", dev_cla: "enum",
                   options: ["starting","mining","paused",
                             "shutting-down","offline"] },

          temperature: ({ p: "sensor", name: "CPU temperature",
                          stat_t: "rig/\($w)/temperature",
                          uniq_id: "rig-\($w)-temperature",
                          dev_cla: "temperature", unit_of_meas: "°C",
                          stat_cla: "measurement" } + $away),

          shutdown: ({ p: "button", name: "Shutdown", cmd_t: "rig/\($w)/cmd",
                       uniq_id: "rig-\($w)-shutdown", pl_prs: "shutdown" } + $away)
        }
        + (if $reboot then
             { restart: ({ p: "button", name: "Restart", cmd_t: "rig/\($w)/cmd",
                           uniq_id: "rig-\($w)-restart", pl_prs: "restart" } + $away) }
           else {} end)
        + (if $suspend then
             { sleep: ({ p: "button", name: "Sleep", cmd_t: "rig/\($w)/cmd",
                         uniq_id: "rig-\($w)-sleep", pl_prs: "sleep" } + $away) }
           else {} end)
        + (if $update_repo != "" then
             { nixos_update: ({ p: "update", name: "NixOS configuration",
                                uniq_id: "rig-\($w)-nixos-update",
                                stat_t: "rig/\($w)/update",
                                cmd_t: "rig/\($w)/cmd",
                                pl_inst: "update",
                                ent_cat: "config" } + $away) }
           else {} end)
        )
      }' \
      | ${pkgs.mosquitto}/bin/mosquitto_pub -q 1 -r \
          -t "homeassistant/device/rig-$worker/config" -s || true
  ''; # `|| true` belongs to this fragment and not to its caller: registering
      # the buttons is the one thing here that may fail without the agent
      # being worth restarting, and a second `|| true` at the call site is a
      # line starting with `||`, which is a shell syntax error rather than a
      # redundancy. `set -e` is on, so it cannot simply be left off.

  agent = pkgs.writeShellScript "rig-mqtt-agent" ''
    set -euo pipefail
    ${setup}

    # The XMRig token gets the same treatment as the broker password, and for
    # the same reason a `-H "Authorization: Bearer ..."` on the command line
    # would not: curl's -K file keeps it out of argv.
    printf 'header = "Authorization: Bearer %s"\n' "$(cat ${xmrigToken})" \
      > ${runtimeDir}/curl

    # The MAC of the interface holding the default route -- what the
    # integration used to read over SSH (const.py, MAC_PROBE) and what Home
    # Assistant's Wake-on-LAN now takes from the device registry instead. A
    # board with several ethernet ports and one cable has exactly one right
    # answer here, and this is it.
    #
    # Left out of the payload entirely when it cannot be read, rather than
    # published empty: an empty connection tuple is something the device
    # registry could match another device on.
    iface=$(${pkgs.iproute2}/bin/ip -o route get 1.1.1.1 2>/dev/null \
              | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    mac=$(${pkgs.iproute2}/bin/ip -o link show "$iface" 2>/dev/null \
            | sed -n 's|.*link/ether \([0-9a-f:]*\).*|\1|p')
    [ -n "$mac" ] || echo "rig-mqtt: no MAC on the default route — this rig cannot be woken." >&2

    # Reduces the XMRig summary to one word, keeping no state of its own.
    #
    # Deliberately only what the machine observes: running, paused, or not yet
    # hashing. Whether a rig has climbed far enough to be *relied on* is not a
    # fact about the miner, it is a judgement made by whoever is allocating
    # power -- with their own threshold and their own tolerance -- so it is
    # decided there, from the hashrate this already publishes, rather than
    # being baked in here and needing four rigs redeployed to change.
    #
    # An unreachable API means the agent is up and XMRig is not, which is what
    # `starting` means -- so that fallback is not an error path.
    state() {
      ${pkgs.curl}/bin/curl -fsS -K ${runtimeDir}/curl \
        http://127.0.0.1:${toString config.rig.mining.apiPort}/1/summary 2>/dev/null \
        | ${pkgs.jq}/bin/jq -r '
            (.hashrate.total[0] // 0) as $h10
            | if (.paused // false) then "paused"
              elif $h10 > 0 then "mining"
              else "starting" end' \
        || echo starting
    }

    # The CPU package temperature in °C, read straight from hwmon: what XMRig
    # does not report, and the usual reason a rig quietly loses hashrate.
    #
    # By label, never the hottest probe: hwmon also carries the chassis, the
    # chipset and the DIMMs, and a plain maximum reports the RAM as the CPU as
    # soon as the miner stops and the package cools. `Package id 0` is Intel's
    # coretemp, `Tctl`/`Tdie` AMD's k10temp; a driver with no labels at all
    # (older k10temp) has only temp1. Prints nothing when no CPU driver is
    # loaded, and the sensor then stays unknown rather than guessing.
    temperature() {
      for hw in /sys/class/hwmon/hwmon*; do
        case "$(cat "$hw/name" 2>/dev/null)" in
          coretemp|k10temp|zenpower) ;;
          *) continue ;;
        esac
        input="$hw/temp1_input"
        for label in "$hw"/temp*_label; do
          case "$(cat "$label" 2>/dev/null)" in
            "Package id 0"|Tdie|Tctl) input="''${label%_label}_input"; break ;;
          esac
        done
        milli=$(cat "$input" 2>/dev/null) || return 0
        echo "$((milli / 1000)).$((milli % 1000 / 100))"
        return 0
      done
    }

    # Publishing runs beside the subscription rather than after it, because
    # mosquitto_sub does not return while the broker is up. The subscriber is
    # the process that matters -- it holds the session carrying the will, so
    # its death is what has to fail the unit -- which is why this loop
    # swallows publish errors instead: a broker blip the subscriber survives
    # should not silently stop the state updates. systemd tears this down with
    # the rest of the cgroup once the subscriber goes.
    (
      # Nothing may claim to be running before the will is armed, and the will
      # is armed by the subscriber below. Retrying here is what waits for it,
      # and incidentally what waits for a broker that is not up yet.
      until pub "$base/state" "$(state)"; do sleep 5; done

      ${discovery}

      installed_ver() {
        if [ -s /etc/nixos/.release ]; then
          head -n 1 /etc/nixos/.release | tr -d '\r\n'
        elif [ -d /etc/nixos/.git ]; then
          ${pkgs.git}/bin/git -c safe.directory=/etc/nixos -C /etc/nixos describe --tags --exact-match 2>/dev/null \
            || ${pkgs.git}/bin/git -c safe.directory=/etc/nixos -C /etc/nixos rev-parse --short HEAD 2>/dev/null \
            || echo "unknown"
        else
          echo "unknown"
        fi
      }

      publish_update() {
        local repo=${lib.escapeShellArg cfg.updateRepo}
        [ -n "$repo" ] || return 0
        local rel tag url summary inst in_prog payload
        rel=$(${pkgs.curl}/bin/curl -fsS --max-time 15 \
          -H "Accept: application/vnd.github+json" \
          -H "User-Agent: rig-mqtt" \
          "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null) || return 0
        tag=$(printf '%s' "$rel" | ${pkgs.jq}/bin/jq -r '.tag_name // empty')
        [ -n "$tag" ] || return 0
        url=$(printf '%s' "$rel" | ${pkgs.jq}/bin/jq -r '.html_url // ""')
        summary=$(printf '%s' "$rel" | ${pkgs.jq}/bin/jq -r '(.body // "") | gsub("\r"; "") | .[0:240]')
        inst=$(installed_ver)
        if ${pkgs.systemd}/bin/systemctl is-active -q rig-update.service 2>/dev/null; then
          in_prog=true
        else
          in_prog=false
        fi
        payload=$(${pkgs.jq}/bin/jq -nc \
          --arg inst "$inst" --arg latest "$tag" --arg url "$url" \
          --arg sum "$summary" --argjson prog "$in_prog" \
          '{installed_version: $inst, latest_version: $latest, title: "NixOS Config", release_url: $url, release_summary: $sum, in_progress: $prog}')
        pub "$base/update" "$payload" || true
      }

      last_update_check=0
      while :; do
        pub "$base/state" "$(state)" || true
        temp=$(temperature)
        if [ -n "$temp" ]; then pub "$base/temperature" "$temp" || true; fi
        if [ -n ${lib.escapeShellArg cfg.updateRepo} ]; then
          now_s=$(date +%s)
          if [ $((now_s - last_update_check)) -ge ${toString cfg.updateCheckInterval} ]; then
            publish_update || true
            last_update_check=$now_s
          fi
        fi
        sleep ${toString cfg.interval}
      done
    ) &

    # The one long-lived connection, and the reason the will works at all: a
    # will belongs to a session, and the broker publishes it when *this*
    # socket dies unannounced -- power cut, network gone, kernel panic. A
    # mosquitto_pub that connects, publishes and disconnects politely takes
    # its will with it and would arm nothing.
    # -k is how quickly a rig that fell over is known to have fallen over.
    #
    # The will is published by the broker when it gives up on this session,
    # and it gives up after one and a half keepalive intervals with nothing
    # heard. mosquitto_sub defaults to 60 s, so a rig whose power is cut sits
    # at a retained `online` for a minute and a half -- measured here, longer
    # still, because a socket killed with the machine sends no FIN and the
    # broker only notices at its own next check.
    #
    # 20 s costs two small packets a minute and buys a rig that is known to be
    # gone within half a minute, which is the timescale the surplus loop makes
    # decisions on. Lower is not better: below the state interval the agent
    # would be the only thing keeping its own session alive.
    # The will lands on the state topic, and `offline` is one of that sensor's
    # values rather than a separate availability flag. That is the whole point
    # of the arrangement: an availability topic marks every entity on the
    # device unavailable, including the one that would have said *why* -- so a
    # rig switched off on purpose and a rig whose power was cut both read
    # `unavailable` in Home Assistant and are indistinguishable there, however
    # carefully they differ on the wire. Measured, not theorised: the two cases
    # were run side by side and looked identical.
    #
    # Here the last retained value survives instead: `shutting-down` for a
    # machine that announced itself on the way out, `offline` for one that
    # never got to. Availability is derived from the same topic in the
    # discovery payload, so the buttons still grey out either way.
    ${pkgs.mosquitto}/bin/mosquitto_sub -q 1 -k 20 -t "$base/cmd" \
      --will-topic "$base/state" --will-payload offline \
      --will-qos 1 --will-retain \
    | while read -r cmd; do
        echo "rig-mqtt: received $cmd"
        # The three words are HASS.Agent's, not this repo's: the Home
        # Assistant integration presses Windows machines and NixOS rigs
        # through one table, so translating them into rig-power's spelling is
        # this end's job.
        #
        # /run/current-system/sw/bin and not the store path, for the reason
        # modules/power.nix gives for its sudo rule: the store path changes
        # every time that script is edited, and this one is stable.
        case "$cmd" in
          shutdown) /run/current-system/sw/bin/rig-power off ;;
          restart)  /run/current-system/sw/bin/rig-power reboot ;;
          sleep)    /run/current-system/sw/bin/rig-power suspend ;;
          update)
            if [ -n ${lib.escapeShellArg cfg.updateRepo} ]; then
              ${pkgs.systemd}/bin/systemctl start --no-block rig-update.service || true
            fi
            ;;
          *)        echo "rig-mqtt: ignoring unknown command $cmd" >&2 ;;
        esac
      done

    # Reached when the subscription ends *without* an error of its own -- a
    # clean DISCONNECT from the broker, say. `set -o pipefail` already carries
    # a failing mosquitto_sub out of the pipeline, but a successful one would
    # leave the agent subscribed to nothing and exit 0, which
    # Restart=on-failure would honour by never bringing it back.
    echo "rig-mqtt: subscription ended, restarting." >&2
    exit 1
  '';

  announce = pkgs.writeShellScript "rig-mqtt-shutdown" ''
    set -euo pipefail

    # This is an ExecStop, so it also runs on `systemctl restart` during a
    # rebuild. Announcing an extinction there would be a lie, and an expensive
    # one: Home Assistant is being taught to trust this message over its own
    # inference.
    [ "$(${pkgs.systemd}/bin/systemctl is-system-running || true)" = "stopping" ] || exit 0

    ${setup}

    # Neither publish may hold the machine up, and `set -e` would let them.
    #
    # This runs on the way to poweroff, and the broker is exactly the thing
    # that might not be there -- it lives on the Home Assistant box, which is
    # on the same LAN and the same power. mosquitto_pub against a host that
    # drops packets rather than refusing them blocks until its own timeout, so
    # the rig would sit there not powering off because it could not say that
    # it was powering off.
    #
    # `timeout` and not mosquitto_pub's own flag, because it has none: `-W`
    # belongs to mosquitto_sub, where it bounds how long to keep listening.
    # mosquitto_pub accepts it, exits 1 with `Unknown option '-W'`, and the
    # `|| true` below then swallows that -- which is how this managed to look
    # like it worked while publishing nothing at all. The symptom was a rig
    # that shut down cleanly and stayed at a retained `online` forever, i.e.
    # exactly the lie this unit exists to prevent.
    # It says so when it fails, rather than swallowing it into `true`. A silent
    # `|| true` is what let the broken flag above survive a deployment: the
    # unit stopped successfully, the machine powered off promptly, and the only
    # evidence that nothing had been published was a retained topic nobody was
    # looking at.
    pub() {
      ${pkgs.coreutils}/bin/timeout 5 \
        ${pkgs.mosquitto}/bin/mosquitto_pub -q 1 -r -t "$1" -m "$2" \
        || echo "rig-mqtt: could not announce $2 on $1" >&2
    }

    # One message, and it is the last word on this rig until it boots again.
    #
    # Nothing retracts availability afterwards, because there is nothing left
    # to retract: `shutting-down` is itself an away state in the discovery
    # payload, so the buttons grey out on the strength of this line alone. And
    # the will does not fire here -- the agent is stopped with a SIGTERM that
    # mosquitto_sub handles, so it disconnects cleanly and the broker discards
    # it -- which is exactly what makes this word survive as the final one,
    # rather than being overwritten by `offline` a moment later.
    pub "$base/state" shutting-down
  '';

  updater = pkgs.writeShellScript "rig-update" ''
    set -euo pipefail
    ${setup}

    repo=${lib.escapeShellArg cfg.updateRepo}
    [ -n "$repo" ] || { echo "rig-update: updateRepo is empty" >&2; exit 1; }

    installed_ver() {
      if [ -s /etc/nixos/.release ]; then
        head -n 1 /etc/nixos/.release | tr -d '\r\n'
      elif [ -d /etc/nixos/.git ]; then
        ${pkgs.git}/bin/git -c safe.directory=/etc/nixos -C /etc/nixos describe --tags --exact-match 2>/dev/null \
          || ${pkgs.git}/bin/git -c safe.directory=/etc/nixos -C /etc/nixos rev-parse --short HEAD 2>/dev/null \
          || echo "unknown"
      else
        echo "unknown"
      fi
    }

    rel=$(${pkgs.curl}/bin/curl -fsS --max-time 20 \
      -H "Accept: application/vnd.github+json" \
      -H "User-Agent: rig-update" \
      "https://api.github.com/repos/$repo/releases/latest")
    tag=$(printf '%s' "$rel" | ${pkgs.jq}/bin/jq -r '.tag_name // empty')
    url=$(printf '%s' "$rel" | ${pkgs.jq}/bin/jq -r '.html_url // ""')
    summary=$(printf '%s' "$rel" | ${pkgs.jq}/bin/jq -r '(.body // "") | gsub("\r"; "") | .[0:240]')
    [ -n "$tag" ] || { echo "rig-update: no latest release tag found for $repo" >&2; exit 1; }

    prev_ver=$(installed_ver)
    pub_status() {
      local inst="$1" prog="$2"
      local payload
      payload=$(${pkgs.jq}/bin/jq -nc \
        --arg inst "$inst" --arg latest "$tag" --arg url "$url" \
        --arg sum "$summary" --argjson prog "$prog" \
        '{installed_version: $inst, latest_version: $latest, title: "NixOS Config", release_url: $url, release_summary: $sum, in_progress: $prog}')
      pub "$base/update" "$payload" || true
    }

    if [ -d /etc/nixos/.git ] && [ -n "$(${pkgs.git}/bin/git -c safe.directory=/etc/nixos -C /etc/nixos status --porcelain 2>/dev/null)" ]; then
      echo "rig-update: refusing to overwrite dirty git worktree in /etc/nixos" >&2
      pub_status "$prev_ver" false
      exit 1
    fi

    pub_status "$prev_ver" true

    tmp=$(mktemp -d)
    rollback() {
      rm -rf "$tmp" /etc/nixos.next
      if [ -d /etc/nixos.prev ] && [ ! -f /etc/nixos/.update-committed ]; then
        rm -rf /etc/nixos
        mv /etc/nixos.prev /etc/nixos
      fi
      pub_status "$(installed_ver)" false
    }
    trap rollback ERR

    ${pkgs.curl}/bin/curl -fsSL --max-time 60 \
      -H "User-Agent: rig-update" \
      "https://api.github.com/repos/$repo/tarball/$tag" -o "$tmp/release.tar.gz"
    rm -rf /etc/nixos.next /etc/nixos.prev
    mkdir -p /etc/nixos.next
    ${pkgs.gnutar}/bin/tar -xzf "$tmp/release.tar.gz" --strip-components=1 -C /etc/nixos.next
    [ -f /etc/nixos.next/flake.nix ] || { echo "rig-update: tarball missing flake.nix" >&2; exit 1; }
    printf '%s\n' "$tag" > /etc/nixos.next/.release

    mv /etc/nixos /etc/nixos.prev
    mv /etc/nixos.next /etc/nixos

    /run/current-system/sw/bin/rig-rebuild switch
    touch /etc/nixos/.update-committed
    rm -rf /etc/nixos.prev /etc/nixos/.update-committed "$tmp"
    pub_status "$tag" false
    echo "rig-update: updated cleanly to $tag"
  '';

in
{
  imports = [ ./mining.nix ./power.nix ];

  options.rig.mqtt = {
    enable = lib.mkEnableOption "MQTT presence, state and power commands";

    broker = lib.mkOption {
      type = lib.types.str;
      example = "192.168.1.42";
      description = ''
        Address of the MQTT broker — the Mosquitto add-on on the Home
        Assistant box. No default on purpose: there is no address that is
        right anywhere, and a rig pointed at the wrong one looks perfectly
        healthy while publishing where nobody listens.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 1883;
      description = "Broker port. Plain MQTT, LAN only.";
    };

    username = lib.mkOption {
      type = lib.types.str;
      default = "miner";
      description = ''
        Broker account, shared by the whole fleet. Shared deliberately: a rig
        publishes under its own worker name whichever account it uses, so one
        account per rig would buy six credentials to rotate and no separation
        that means anything.
      '';
    };

    passwordFile = lib.mkOption {
      # str and not path: a Nix path literal is copied into the world-readable
      # store, publishing the password to every local user.
      type = lib.types.str;
      default = "/etc/mqtt/password";
      description = ''
        File holding the broker password, outside the Nix store, written per
        rig by scripts/mk-secrets.sh and shipped by `nixos-anywhere
        --extra-files` exactly like the XMRig token.

        Missing, the agent does not start at all rather than crash-looping —
        see the ConditionPathExists below.
      '';
    };

    interval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = ''
        Seconds between state publications. One local HTTP call and one
        retained message, so it is cheap; what it really sets is how long Home
        Assistant can be wrong about a rig that has just started hashing.
      '';
    };

    updateRepo = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "owner/nixos-wolf-rig";
      description = ''
        GitHub owner/repo whose Releases feed a Home Assistant MQTT update
        entity on this rig's device (Settings -> System -> Updates). Empty
        disables the update entity and makes no external requests.
      '';
    };

    updateCheckInterval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3600;
      description = "Seconds between GitHub latest-release checks.";
    };
  };

  config = lib.mkIf cfg.enable {

    assertions = [{
      assertion = power.enable;
      message = ''
        rig.mqtt.enable requires rig.power.enable: the buttons this agent
        publishes are pressed by running `rig-power`, which modules/power.nix
        only installs when it is enabled.
      '';
    }];

    systemd.services.rig-mqtt = {
      description = "Announce rig state over MQTT and take power commands";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      # A missing password file means a rig installed without its secrets, and
      # no amount of restarting fixes that. A failed condition leaves one line
      # in the journal and an inactive unit, where Restart= would leave a unit
      # failing every ten seconds for the life of the machine.
      unitConfig.ConditionPathExists = cfg.passwordFile;

      serviceConfig = {
        Type = "simple";
        # Root, rather than a dedicated user with a sudo grant. That
        # alternative needs the account, a LoadCredential for each of the two
        # 0600 secrets it reads, and a sudo rule for rig-power -- and
        # rig-power powers the machine off, so the grant is root's authority
        # reached through one more moving part. What is given up is the caller
        # in rig-power's journal line, which would name a service account
        # either way; what asked is an MQTT topic, and the agent logs the
        # command it received one line before it runs it.
        User = "root";
        ExecStart = "${agent}";
        # on-failure and not always: the script exits 0 in exactly one case,
        # an empty password file, and that is the case where restarting is
        # pointless.
        Restart = "on-failure";
        RestartSec = 10;
        CapabilityBoundingSet = "";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ runtimeDir ];
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" "~@privileged" "~@mount" "~@reboot" "~@swap" "~@clock" "~@module" "~@raw-io" "~@debug" ];
      };
    };

    # `shutting-down`, and the unit ordering that is the whole difficulty.
    #
    # The obvious shape -- DefaultDependencies=no, WantedBy=poweroff.target,
    # Before=poweroff.target -- publishes nothing, ever. Units pulled in that
    # way run at the very end of the shutdown transaction, once the network
    # units have been stopped and the link is down, so mosquitto_pub blocks
    # until it times out and the machine powers off regardless. The message
    # never leaves, and nothing about the unit looks wrong.
    #
    # So this is an ordinary service and its ExecStop is the hook. systemd
    # stops units in the reverse of the order it started them, which makes
    # After=network-online.target on the way up mean "before the network goes
    # away" on the way down. Its default dependencies already carry
    # Conflicts=shutdown.target and Before=shutdown.target -- that *is* the
    # "before poweroff" that was wanted, with a working network, which the
    # literal reading does not have.
    #
    # RemainAfterExit is what makes ExecStop run at all: without it the unit
    # is already inactive by then and systemd has nothing left to stop.
    systemd.services.rig-mqtt-shutdown = {
      description = "Announce a clean shutdown over MQTT";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" "rig-mqtt.service" ];
      wants = [ "network-online.target" ];
      unitConfig.ConditionPathExists = cfg.passwordFile;

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.coreutils}/bin/true";
        ExecStop = "${announce}";
        # A hard ceiling on top of the client's own -W, because the two guard
        # different things: -W bounds one publish, this bounds the whole hook,
        # including a DNS lookup or a TCP handshake that hangs before either
        # publish begins. Whatever happens, the rig is a quarter of a minute
        # from powering off.
        TimeoutStopSec = 15;
        CapabilityBoundingSet = "";
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectClock = true;
        ProtectControlGroups = true;
        ProtectHome = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ runtimeDir ];
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" "~@privileged" "~@mount" "~@reboot" "~@swap" "~@clock" "~@module" "~@raw-io" "~@debug" ];
      };
    };
    systemd.tmpfiles.rules = [ "d ${runtimeDir} 0700 root root -" ];

    # Coming back from `rig-power suspend`, on the same NixOS-specific target
    # modules/power.nix explains at length for rig-wol-resume.
    #
    # A restart rather than a couple of publishes, because what S3 broke is
    # the socket and not the messages. Suspend freezes the agent with its
    # connection open; the broker gives up on it after a keepalive or two and
    # publishes the will, so Home Assistant already believes this rig is gone,
    # and the thawed mosquitto_sub is holding a session the broker has
    # forgotten. Publishing `online` from a fresh mosquitto_pub would answer
    # that and leave the rig with no armed will at all. Restarting reconnects,
    # re-arms it, and republishes availability, discovery and state.
    #
    # Not strictly required -- mosquitto_sub's keepalive notices the dead
    # socket eventually and the unit restarts on its own. This turns "within a
    # minute or two" into "on resume", which matters because a rig is usually
    # woken by something that wants to use it now.
    systemd.services.rig-update = lib.mkIf (cfg.updateRepo != "") {
      description = "Update /etc/nixos from latest GitHub release and rebuild";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      restartIfChanged = false;
      unitConfig.X-StopOnRemoval = false;
      environment =
        config.nix.envVars
        // {
          HOME = "/root";
        }
        // config.networking.proxy.envVars;
      path = [
        pkgs.coreutils
        pkgs.gnutar
        pkgs.xz.bin
        pkgs.gzip
        pkgs.git
        pkgs.curl
        pkgs.jq
        config.nix.package.out
        config.system.build.nixos-rebuild
        config.programs.ssh.package
        pkgs.systemd
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${updater}";
      };
    };

    systemd.services.rig-mqtt-resume = {
      description = "Reconnect the MQTT agent after resume from suspend";
      wantedBy = [ "post-resume.target" ];
      after = [ "suspend.target" "post-resume.service" ];

      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.systemd}/bin/systemctl restart rig-mqtt.service";
      };
    };

    # The CPU temperature above reads coretemp, which is not always loaded on
    # its own. AMD's k10temp is, through PCI autoloading.
    boot.kernelModules = [ "coretemp" ];

    # For `mosquitto_sub -h <broker> -t '#' -v` from the rig itself, which is
    # how you find out whether the fleet's messages look like the protocol
    # says they should.
    environment.systemPackages = [ pkgs.mosquitto ];

    # Same reasoning as the XMRig token: the file
    # lives outside the store by design, so its absence is only knowable on
    # the running machine -- and here the unit simply never starts, which is
    # quiet enough to miss.
    system.activationScripts.rigMqttPassword = ''
      if [ ! -f ${cfg.passwordFile} ]; then
        echo "WARNING: ${cfg.passwordFile} is missing — this rig will not announce itself over MQTT."
        echo "  sudo install -Dm600 /dev/stdin ${cfg.passwordFile} <<< 'the fleet password'"
      fi
    '';
  };
}
