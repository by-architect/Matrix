# mhrs — MHRS: hospital appointments.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "tr.gov.saglik.MHRSMOBIL"   # MHRS
  ];

  android.apps."tr.gov.saglik.MHRSMOBIL".backup = true;
}
