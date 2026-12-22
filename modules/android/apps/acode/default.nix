# acode — Acode: a code editor, with a terminal and Git.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.foxdebug.acode   # Acode
  ];
  android.apps."com.foxdebug.acode".backup = true;
}
