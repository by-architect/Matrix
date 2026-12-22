# nextcloud — Nextcloud: syncs files with the Nextcloud server.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.nextcloud.client   # Nextcloud
  ];

  android.apps."com.nextcloud.client" = {
    backup = true;
    battery = "unrestricted";                     # syncs in the background
    network.unrestrictedData = true;              # syncs even with Data Saver on
    access.installUnknownApps = true;             # opens APKs it synced
  };
}
