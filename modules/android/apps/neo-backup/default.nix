# neo-backup — Neo Backup: backs up apps and their data.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.machiav3lli.backup   # Neo Backup
  ];

  android.apps."com.machiav3lli.backup".battery = "unrestricted";   # its scheduled backups run in the background
}
