# e-devlet — e-Devlet Kapısı: government services.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "tr.gov.turkiye.edevlet.kapisi"   # e-Devlet Kapısı
  ];

  android.apps."tr.gov.turkiye.edevlet.kapisi".backup = true;
}
