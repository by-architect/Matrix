# etchdroid — EtchDroid: writes ISO images to USB sticks.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    eu.depau.etchdroid   # EtchDroid
  ];
  android.apps."eu.depau.etchdroid".backup = true;
}
