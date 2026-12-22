# moovit — Moovit (com.tranzmate).
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.tranzmate"   # Moovit
  ];

  android.apps."com.tranzmate".battery = "restricted";   # never in the background
  android.apps."com.tranzmate".backup = true;
}
