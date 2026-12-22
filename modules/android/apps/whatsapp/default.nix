# whatsapp — WhatsApp.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.whatsapp"   # WhatsApp
  ];

  android.apps."com.whatsapp".battery = "restricted";   # not in the background
  android.apps."com.whatsapp".backup = true;
}
