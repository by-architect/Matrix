# izzyondroid — IzzyOnDroid: an app for the IzzyOnDroid repository.
#
# Installs it from izzyondroid (modules/android/repos/izzyondroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/izzyondroid.nix ];

  android.packages.izzyondroid = with pkgs.izzyondroid; [
    "in.sunilpaulmathew.izzyondroid"   # in quotes: "in" is a Nix word
  ];
  android.apps."in.sunilpaulmathew.izzyondroid".backup = true;
}
