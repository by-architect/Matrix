# osiris's disk, for disko: what nixos-anywhere makes when it installs the
# machine, and the file systems NixOS mounts every boot (no
# hardware-configuration.nix needed).
#
# Hetzner Cloud boots it with UEFI from its one disk, /dev/sda (virtio-scsi):
#   ESP   512 MB  FAT, /boot: systemd-boot and the kernels
#   root  the rest, ext4, /
#
# Changing this file does nothing to a machine already installed: disko only
# runs at install time (scripts: setup-server-nixos.sh), and wipes the disk then.
{
  disko.devices.disk.main = {
    type = "disk";
    device = "/dev/sda";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          size = "512M";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "umask=0077" ];
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
          };
        };
      };
    };
  };
}
