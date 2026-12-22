# google-translate — Google Translate.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.google.android.apps.translate"   # Google Translate
  ];

  android.apps."com.google.android.apps.translate".backup = true;
}
