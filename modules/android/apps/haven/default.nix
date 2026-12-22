# haven — Haven: an SSH client (and VNC, RDP, SFTP).
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    sh.haven.app   # Haven
  ];

  android.apps."sh.haven.app".battery = "unrestricted";   # keeps sessions in the background
  android.apps."sh.haven.app".backup = true;
}
