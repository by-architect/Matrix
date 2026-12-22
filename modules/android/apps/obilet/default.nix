# obilet — obilet: bus and plane tickets.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.obilet.androidside"   # obilet
  ];

  android.apps."com.obilet.androidside".backup = true;
}
