# newpipe — NewPipe: YouTube, without Google's account.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    org.schabi.newpipe   # NewPipe
  ];

  android.apps."org.schabi.newpipe".access.displayOverOtherApps = true;   # the popup player
  android.apps."org.schabi.newpipe".backup = true;
}
