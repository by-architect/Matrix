# image-toolbox — Image Toolbox: edits, makes and converts images.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    ru.tech.imageresizershrinker   # Image Toolbox
  ];
  android.apps."ru.tech.imageresizershrinker".backup = true;
}
