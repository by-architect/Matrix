# telegram — Telegram: messages and calls.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "org.telegram.messenger"   # Telegram
  ];
  android.apps."org.telegram.messenger".backup = true;
}
