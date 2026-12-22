# f-droid — F-Droid: the app store of free apps.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    org.fdroid.fdroid   # F-Droid
  ];

  android.apps."org.fdroid.fdroid".access.installUnknownApps = true;   # installs apps

  android.apps."org.fdroid.fdroid".backup = true;
}
