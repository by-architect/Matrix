# bundle — Bundle (com.dwarfplanet.bundle): news.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.dwarfplanet.bundle"   # Bundle
  ];

  android.apps."com.dwarfplanet.bundle".backup = true;
}
