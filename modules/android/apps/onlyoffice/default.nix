# onlyoffice — ONLYOFFICE Documents.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.onlyoffice.documents"   # ONLYOFFICE Documents
  ];
  android.apps."com.onlyoffice.documents".backup = true;
}
