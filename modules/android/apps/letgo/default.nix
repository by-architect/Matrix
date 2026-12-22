# letgo — letgo (com.abtnprojects.ambatana): second-hand buying and selling.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.abtnprojects.ambatana"   # letgo
  ];

  android.apps."com.abtnprojects.ambatana".backup = true;
}
