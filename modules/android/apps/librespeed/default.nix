# librespeed — LibreSpeed: measures the internet connection's speed.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.dosse.speedtest   # LibreSpeed
  ];
  android.apps."com.dosse.speedtest".backup = true;
}
