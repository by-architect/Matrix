# localsend — LocalSend: sends files to the devices nearby.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; its data (its
# settings) is backed up.
# F-Droid's builds are signed with another key than Google Play's, so they cannot update a copy from Google Play,
# and a build stops while the phone has one. To move it: let it be backed up (su -c nixup-backup now
# org.localsend.localsend_app), uninstall it; the next build installs it from F-Droid and brings its data back from
# the backup.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    org.localsend.localsend_app   # LocalSend
  ];

  android.apps."org.localsend.localsend_app".access.installUnknownApps = true;   # opens APKs it received
}
