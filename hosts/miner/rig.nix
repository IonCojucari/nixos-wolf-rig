{ ... }:

# Headless mining-only rig using the shared nixos-wolf-rig module switches.
# All gaming/streaming/voice/GitLab modules are disabled.

{
  rig.modules = {
    streaming = false;
    mining = true;
    power = true;
    mqtt = true;
    tailscale = false;
    whisper = false;
    voice = false;
    gitlab = false;
    gitlabRunner = false;
    tcpBbr = false;
    beszel = false; # enabled in private rig.toml with hubUrl, key, /etc/beszel/token.env
    mediaStorage = false; # NFSv4 /srv/media share for Home Assistant / Jellyfin / *arr
  };

  rig.mining = {
    pool = {
      url = "pool.supportxmr.com:443";
      wallet = "YOUR_MONERO_ADDRESS";
      workerName = null;
    };
    oneGbPages = true;
    maxThreadsHint = 100;
  };

  rig.power = {
    wakeOnLan = true;
    controlUser = "ha";
    allowReboot = true;
    allowSuspend = true;
  };

  rig.mqtt = {
    broker = "192.168.1.50";
  };
}
