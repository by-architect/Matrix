# calendula — Calendula: the calendar app, with no network access (the phone's own is off: modules/android/apps/etar).
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    de.jeanlucmakiola.calendula   # Calendula
  ];
  android.apps."de.jeanlucmakiola.calendula".backup = true;
}
