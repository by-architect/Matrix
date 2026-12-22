# stremio — Stremio: films and series.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.stremio.one"   # Stremio
  ];
  android.apps."com.stremio.one".backup = true;
}
