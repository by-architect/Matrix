# adaway — AdAway: blocks ads (a hosts file, with root).
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    org.adaway   # AdAway
  ];

  android.apps."com.foxdebug.acode".backup = true;
}
