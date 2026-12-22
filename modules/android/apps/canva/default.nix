# canva — Canva.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.canva.editor"   # Canva
  ];

  android.apps."com.canva.editor".language = "tr-TR";   # in Turkish

  android.apps."com.canva.editor".backup = true;
}
