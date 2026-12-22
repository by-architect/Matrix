# cli-base — everyday terminal tools, wanted on every machine.
# Archives, video and downloads, disks and USB, and two AI assistants.
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/cli-base.nix ];
{ config, pkgs, pkgs-unstable, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
      vim
      rar
      appimage-run
      usbutils
      ffmpeg
      wf-recorder
      p7zip
      yt-dlp
      pkgs-unstable.claude-code
      speedtest-cli
      gdu
      inotify-tools
      rsync
      ntfs3g
      # Here and not in media-base: the server wants vlc without the chat apps.
      vlc
      # Writes an installer image to a USB stick; belongs with usbutils.
      bootiso
      pkgs-unstable.antigravity-cli
    ];
  };
}
