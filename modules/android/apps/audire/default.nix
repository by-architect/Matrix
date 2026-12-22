# audire — Audire: names the song playing around.
#
# Installs it from izzyondroid (modules/android/repos/izzyondroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/izzyondroid.nix ];

  android.packages.izzyondroid = with pkgs.izzyondroid; [
    com.alexmercerind.audire   # Audire
  ];
  android.apps."com.alexmercerind.audire".backup = true;
}
