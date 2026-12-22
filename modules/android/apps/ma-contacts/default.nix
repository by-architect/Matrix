# ma-contacts — MA Contacts: the contacts app (the phone's own is off: modules/android/apps/contacts).
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.vayunmathur.contacts   # MA Contacts
  ];
  android.apps."com.vayunmathur.contacts".backup = true;
}
