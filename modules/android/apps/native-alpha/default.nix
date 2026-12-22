# native-alpha — Native Alpha: websites as full-screen apps.
#
# Installs it from izzyondroid (modules/android/repos/izzyondroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/izzyondroid.nix ];

  android.packages.izzyondroid = with pkgs.izzyondroid; [
    com.cylonid.nativealpha   # Native Alpha
  ];
  android.apps."com.cylonid.nativealpha".backup = true;
}
