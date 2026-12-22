# turk-telekom — Türk Telekom Online İşlemler (com.ttech.android.onlineislem): the line's account.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.ttech.android.onlineislem"   # Türk Telekom Online İşlemler
  ];

  android.apps."com.ttech.android.onlineislem".backup = true;
}
