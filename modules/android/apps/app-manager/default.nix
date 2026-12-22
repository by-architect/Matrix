# app-manager — App Manager: controls apps (their components, permissions, ...).
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    io.github.muntashirakon.AppManager   # App Manager
  ];

  android.apps."io.github.muntashirakon.AppManager".access.installUnknownApps = true;   # installs APKs
  android.apps."io.github.muntashirakon.AppManager".backup = true;
}
