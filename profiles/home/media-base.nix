# media-base — everyday desktop apps: chat, notes, video, images, calendar.
# Also turns on default-apps (which program opens which file type).
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/media-base.nix ];
{ config, pkgs, lib, ... }:
{
  # The default apps for videos, images, mail and folders.
  imports = [ ./default-apps.nix ];

  config = {
    home.packages = with pkgs; [
      telegram-desktop
      freetube
      localsend
      obsidian
      librechat
      zapzap
      qbittorrent
      signal-desktop
      scrcpy # screen mirroring for physical devices
      remmina # RDP/VNC/SPICE remote desktop client
      proton-vpn
      loupe
      gimp # loupe can only view; this is for actually editing/cropping images and gifs
      super-productivity
      element-desktop
      vlc
      khal
      vdirsyncer
      tor-browser
    ];
  };
}
