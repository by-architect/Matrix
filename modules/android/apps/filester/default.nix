# filester — Filester: shares files through temporary cloud storage.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.roozbehzarei.filester   # Filester
  ];
  android.apps."com.roozbehzarei.filester".backup = true;
}
