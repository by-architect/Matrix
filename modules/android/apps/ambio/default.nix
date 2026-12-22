# ambio — Ambio: ambient sounds and a focus timer.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.jbgsoft.ambio   # Ambio
  ];
  android.apps."com.jbgsoft.ambio".backup = true;
}
