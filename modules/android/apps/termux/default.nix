# termux — Termux: a Linux terminal with its own packages, with Termux:API (phone functions) and Termux:Boot (scripts at boot).
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.termux        # Termux: terminal
    com.termux.api    # Termux:API: phone functions for Termux
    com.termux.boot   # Termux:Boot: Termux scripts at boot
  ];

  # The three share one Android user, so network settings of one are those of all.
  android.apps."com.termux" = {
    backup = true;
    battery = "unrestricted";                     # keeps running in the background
    network.mobile = false;                       # Wi-Fi only
  };
  android.apps."com.termux.api" = {
    backup = true;
    battery = "unrestricted";
    access.displayOverOtherApps = true;           # dialogs over other apps
  };
  android.apps."com.termux.boot".battery = "unrestricted";
  android.apps."com.termux.boot".backup = true;
}
