# ezan-vakti — Ezan Vakti (com.mobilexsoft.ezanvakti): prayer times.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.mobilexsoft.ezanvakti"   # Ezan Vakti
  ];
  android.apps."com.mobilexsoft.ezanvakti".backup = true;
}
