# device-info — Device Info (com.ytheekshana.deviceinfo).
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.ytheekshana.deviceinfo"   # Device Info
  ];

  android.apps."com.ytheekshana.deviceinfo".backup = true;
}
