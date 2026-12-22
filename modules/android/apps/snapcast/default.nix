# snapcast — Snapcast: multi-room audio, in step with the PCs.
#
# Installs it from izzyondroid (modules/android/repos/izzyondroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/izzyondroid.nix ];

  android.packages.izzyondroid = with pkgs.izzyondroid; [
    de.badaix.snapcast   # Snapcast
  ];
  android.apps."de.badaix.snapcast".backup = true;
}
