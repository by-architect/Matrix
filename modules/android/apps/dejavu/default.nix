# dejavu — Dejavu: the browser, and the default one.
#
# Installs it from byarchitect (modules/android/repos/byarchitect.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/byarchitect.nix ];

  android.packages.byarchitect = with pkgs.byarchitect; [
    com.byarchitect.dejavu   # Dejavu
  ];

  android.apps."com.byarchitect.dejavu".defaultFor = [ "browser" ];   # opens the links
  android.apps."com.byarchitect.dejavu".backup = true;
}
