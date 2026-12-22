# neo-store — Neo Store: an F-Droid app store.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.machiav3lli.fdroid   # Neo Store
  ];

  android.apps."com.machiav3lli.fdroid" = {
    battery = "unrestricted";                     # checks for updates in the background
    access.installUnknownApps = true;             # installs apps
    backup = true;
  };
}
