# ffshare — FFShare: shrinks images, videos and audio (ffmpeg) before sharing them.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.caydey.ffshare   # FFShare
  ];
  android.apps."com.caydey.ffshare".backup = true;
}
