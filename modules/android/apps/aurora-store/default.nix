# aurora-store — Aurora Store: Google Play's apps, without Google's account.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    com.aurora.store   # Aurora Store
  ];

  android.apps."com.aurora.store" = {
    backup = true;
    battery = "unrestricted";                     # runs in the background
    access.installUnknownApps = true;             # installs apps
  };
}
