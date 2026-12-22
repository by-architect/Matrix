# amaze — Amaze: a file manager.
#
# Installs it from izzyondroid (modules/android/repos/izzyondroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.amaze.filemanager   # Amaze
  ];
  android.apps."com.amaze.filemanager".backup = true;
}
