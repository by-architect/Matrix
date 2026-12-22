# kentkart — Kentkart: transit cards.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "kentkart.mobile.cordova"   # Kentkart
  ];

  android.apps."kentkart.mobile.cordova".backup = true;
}
