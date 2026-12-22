# libretorrent — LibreTorrent: a torrent client.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    org.proninyaroslav.libretorrent   # LibreTorrent
  ];
  android.apps."org.proninyaroslav.libretorrent".backup = true;
}
