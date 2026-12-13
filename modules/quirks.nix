{ config, lib, ... }:

let
  cfg = config.rig.quirks;
in
{
  options.rig.quirks = {
    maskGpes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "0x69" ];
      description = ''
        ACPI General Purpose Events to mask before the kernel evaluates them,
        as hex strings (adds acpi_mask_gpe=<gpe> to boot.kernelParams).
      '';
    };
  };

  config = {
    boot.kernelParams = map (gpe: "acpi_mask_gpe=${gpe}") cfg.maskGpes;
  };
}
