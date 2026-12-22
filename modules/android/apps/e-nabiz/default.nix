# e-nabiz — e-Nabız: health records.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "tr.gov.saglik.enabiz"   # e-Nabız
  ];

  android.apps."tr.gov.saglik.enabiz".backup = true;
}
