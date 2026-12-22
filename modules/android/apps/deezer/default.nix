# deezer — Deezer: music.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "deezer.android.app"   # Deezer
  ];

  android.apps."deezer.android.app".backup = true;
}
