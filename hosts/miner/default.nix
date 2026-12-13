{ config, pkgs, lib, ... }:

{
  imports = [ ./rig.nix ./disks.nix ];

  boot.loader.systemd-boot = {
    enable = true;
    # Bounded for 512 MiB ESPs on existing mining rigs.
    configurationLimit = 5;
  };
  boot.loader.efi.canTouchEfiVariables = true;

  hardware.enableRedistributableFirmware = true;
  hardware.cpu.amd.updateMicrocode = true;
  hardware.cpu.intel.updateMicrocode = true;

  boot.initrd.availableKernelModules = [
    "nvme" "ahci" "ata_piix" "sata_nv" "sata_via" "sd_mod" "sr_mod" "ehci_pci" "xhci_pci" "usbhid" "usb_storage" "uas"
  ];

  # Empty so rig-hostname below derives a unique, stable miner-<8hex> name
  # from /etc/machine-id at boot (matching existing HA/MQTT/XMRig identities).
  networking.hostName = "";
  networking.useDHCP = lib.mkDefault true;
  networking.networkmanager.enable = false;
  networking.nftables.enable = true;

  services.resolved = {
    enable = true;
    settings.Resolve = {
      DNSOverTLS = "true";
      DNSSEC = "false";
      FallbackDNS = [ "9.9.9.10#dns.quad9.net" "1.1.1.1#cloudflare-dns.com" ];
    };
  };
  networking.nameservers = [ "9.9.9.10#dns.quad9.net" "1.1.1.1#cloudflare-dns.com" ];
  networking.dhcpcd.extraConfig = "nohook resolv.conf";

  systemd.services.rig-hostname = {
    description = "Derive a unique hostname from the machine ID";
    wantedBy = [ "network-pre.target" ];
    before = [ "network-pre.target" ];
    unitConfig.ConditionPathExists = "/etc/machine-id";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      id=$(cut -c1-8 /etc/machine-id)
      echo "miner-$id" > /proc/sys/kernel/hostname
      echo "rig-hostname: hostname set to miner-$id"
    '';
  };

  time.timeZone = "Europe/Paris";
  i18n.defaultLocale = "en_GB.UTF-8";
  console.keyMap = "fr";

  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nix.settings.trusted-users = [ "root" "@wheel" ];
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 30d";
  };

  users.users.${config.rig.admin.name} = {
    isNormalUser = true;
    description = "Administrator";
    extraGroups = [ "wheel" ] ++ lib.optional config.virtualisation.docker.enable "docker";
    hashedPasswordFile = "/etc/${config.rig.admin.name}.passwd";
    openssh.authorizedKeys.keys = config.rig.admin.sshKeys;
  };

  users.users.ha = {
    isNormalUser = true;
    description = "Home Assistant remote control";
    openssh.authorizedKeys.keys = config.rig.homeAssistant.sshKeys;
  };

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitEmptyPasswords = false;
      PermitRootLogin = "no";
    };
  };

  security.sudo.wheelNeedsPassword = false;

  assertions = [{
    assertion = config.rig.admin.sshKeys != [ ] || config.rig.admin.loginSetAtInstall;
    message = ''
      rig.admin.sshKeys is empty: the installed machine would be
      unreachable (key-only sshd, PermitRootLogin=no, no desktop).
    '';
  }];

  environment.systemPackages = with pkgs; [
    htop
    tmux
    git
    pciutils
    lm_sensors
    (writeShellScriptBin "rig-rebuild" ''
      private=/etc/nixos-private
      args=()
      if [ -d "$private/.git" ]; then
        args+=(--override-input private "git+file://$private")
      elif [ -d "$private" ]; then
        args+=(--override-input private "path:$private")
      fi
      exec nixos-rebuild "$@" --flake "/etc/nixos#miner" "''${args[@]}"
    '')
  ];

  system.stateVersion = "25.11";
}
