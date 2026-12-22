# abb-akilli-kent — ABB Akıllı Kent (abbbilgiislem.abbakllkentuygulamas): the city's services.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "abbbilgiislem.abbakllkentuygulamas"   # ABB Akıllı Kent
  ];

  android.apps."abbbilgiislem.abbakllkentuygulamas".backup = true;
}
