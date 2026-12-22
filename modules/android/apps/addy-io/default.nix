# addy-io — addy.io (host.stjin.anonaddy): email aliases.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    host.stjin.anonaddy   # addy.io
  ];

  android.apps."host.stjin.anonaddy".backup = true;
}
