# media-music — audio tools: Audacity, cmus, ffmpeg, and demucs (splits songs).
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/media-music.nix ];
{ config, pkgs, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
    ffmpeg
    audacity
    demucs-rs
    cmus
    ];

    # LMMS is not listed here: it needs a Qt5 Wayland fix, so it has its own
    # app module (modules/home-manager/apps/lmms, imported by the host).
  };
}
