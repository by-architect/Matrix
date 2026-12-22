# tor-browser — Tor Browser: browsing through Tor.
#
# Installs it from guardianproject (modules/android/repos/guardianproject.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/guardianproject.nix ];

  android.packages.guardianproject = with pkgs.guardianproject; [
    org.torproject.torbrowser   # Tor Browser
  ];
  android.apps."org.torproject.torbrowser".backup = true;
}
