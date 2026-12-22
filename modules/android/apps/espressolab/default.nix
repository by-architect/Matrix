# espressolab — Espressolab (com.technoface.espressolablive): the café's app.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.technoface.espressolablive"   # Espressolab
  ];

  android.apps."com.technoface.espressolablive".backup = true;
}
