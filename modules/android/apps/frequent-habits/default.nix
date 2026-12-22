# frequent-habits — Frequent Habits: a habit tracker.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.frequent.habits   # Frequent Habits
  ];
  android.apps."com.frequent.habits".backup = true;
}
