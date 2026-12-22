# vlc — VLC: plays video and music.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    org.videolan.vlc   # VLC
  ];

  # Its data backed up without Android/data, where its 160 MB of thumbnails are (made again).
  android.apps."org.videolan.vlc".backup = { include = [ "data" "deviceData" ]; };
}
