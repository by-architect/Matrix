# Linux saves a hibernation image to a single swap area. Keep ordinary disk
# swapping on the file first, including when zram empties before hibernation.
{ config, lib, ... }:

let
  # The hardware file lists the unlocked partition by its swap UUID. The
  # initrd already unlocks it. Don't guess if the layout changes.
  partition = lib.findSingle
    (swap: lib.hasPrefix "/dev/disk/by-uuid/" swap.device && !swap.randomEncryption.enable)
    null null config.swapDevices;
in
{
  # Extend the existing entries in /etc/nixos/hardware-configuration.nix.
  # Adding another swapDevices list would register the same file twice.
  options.swapDevices = lib.mkOption {
    type = lib.types.listOf (lib.types.submodule ({ config, ... }: {
      config.priority = lib.mkIf (config.device == "/var/lib/swapfile") 10;
    }));
  };

  config.boot.resumeDevice = lib.mkIf (partition != null) (lib.mkDefault partition.device);
}
