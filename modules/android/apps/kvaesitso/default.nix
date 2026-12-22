# kvaesitso — Kvaesitso: the home screen, search first.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    de.mm20.launcher2.release   # Kvaesitso
  ];

  android.apps."de.mm20.launcher2.release" = {
    backup = true;
    defaultFor = [ "home" ];                      # the home screen
    access.accessibility = true;                  # gestures, locking the screen
  };
}
