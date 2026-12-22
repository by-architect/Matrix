# firefox — Firefox (Fennec, F-Droid's Firefox, is another app).
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "org.mozilla.firefox"   # Firefox
  ];
  android.apps."org.mozilla.firefox".backup = true;
}
