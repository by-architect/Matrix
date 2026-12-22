# davx5 — DAVx5: syncs calendars and contacts (CalDAV, CardDAV) with the Nextcloud server.
#
# Installs it from izzyondroid (modules/android/repos/izzyondroid.nix, imported here) and keeps it up to date; and sets it up as below.
# Not needed for Nextcloud's calendars and contacts: Nixup's services.caldav syncs them with DAVx5's own sync code and no
# DAVx5 app (hosts/logos does that). With both, every calendar and address book shows twice.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/izzyondroid.nix ];

  android.packages.izzyondroid = with pkgs.izzyondroid; [
    at.bitfire.davdroid   # DAVx5
  ];

  android.apps."at.bitfire.davdroid".battery = "unrestricted";   # syncs in the background

  # Its backup needs "accounts" in the phone's android.backup.defaults.include (Nixup's default; hosts/logos has it):
  # its CalDAV and CardDAV accounts (with their passwords, address books and sync settings) are in Android's account
  # settings, not in its data, and Android removes them with the app. A restore adds them again, so a reinstalled
  # DAVx5 syncs at once rather than being signed in to Nextcloud again by hand. (Its own backup.include cannot ask
  # for them yet: Nixup 0.1.3 takes "accounts" only in the defaults.)
}
