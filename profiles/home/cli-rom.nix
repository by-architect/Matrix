# cli-rom — tools for flashing and unpacking Android phone ROMs.
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/cli-rom.nix ];
{ config, pkgs, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
      android-tools # adb, fastboot
      openssl
      multipath-tools
      brotli
      scrcpy # screen mirroring for physical devices
    ];
  };
}
