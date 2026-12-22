# altos-adventure — Alto's Adventure: a game.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.noodlecake.altosadventure"   # Alto's Adventure
  ];
  android.apps."com.noodlecake.altosadventure".backup = true;
}
