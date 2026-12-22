# fennec — Fennec: Firefox, as F-Droid builds it.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    org.mozilla.fennec_fdroid   # Fennec
  ];
  android.apps."org.mozilla.fennec_fdroid".backup = true;
}
