# gboard — Gboard: Google's keyboard.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.google.android.inputmethod.latin"   # Gboard
  ];
  android.apps."com.google.android.inputmethod.latin".backup = true;
}
