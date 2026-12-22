# proton-vpn — Proton VPN.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
# F-Droid's builds are signed with another key than Google Play's, so they cannot update a copy from Google Play,
# and a build stops while the phone has one. To move it: uninstall it; the next build installs it from F-Droid, and
# it asks for its login again.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    ch.protonvpn.android   # Proton VPN
  ];

  android.apps."ch.protonvpn.android".backup = true;
}
