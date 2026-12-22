# magisk — Magisk: root, and the Seraph module's home.
#
# Installs it from izzyondroid (modules/android/repos/izzyondroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/izzyondroid.nix ];

  android.packages.izzyondroid = with pkgs.izzyondroid; [
    com.topjohnwu.magisk   # Magisk
  ];

  android.apps."com.topjohnwu.magisk".access.installUnknownApps = true;   # its own updates
  android.apps."com.topjohnwu.magisk".backup = true;
}
