# chatlaunch — ChatLaunch: starts a WhatsApp chat with a number, no contact needed.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    dev.theolm.wwc   # ChatLaunch
  ];
  android.apps."dev.theolm.wwc".backup = true;
}
