# aves-libre — Aves Libre: a gallery and metadata explorer.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    deckers.thibault.aves.libre   # Aves Libre
  ];
  android.apps."deckers.thibault.aves.libre".backup = true;
}
