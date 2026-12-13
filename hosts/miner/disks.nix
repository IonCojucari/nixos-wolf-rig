{
  # Single-disk headless mining rig using the `disk-main-*` partition labels
  # created by nixos-xmrig-flake (overridden per rig in /etc/nixos-private).
  rig.disk = {
    system = "/dev/disk/by-id/CHANGEME";
    data = null;
    systemName = "main";
    swapSize = "4G";
    swapRandomEncryption = true;
  };
}
