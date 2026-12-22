# torrent-search — Torrent Search: searches several torrent sites at once.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.prajwalch.torrentsearch   # Torrent Search
  ];
  android.apps."com.prajwalch.torrentsearch".backup = true;
}
