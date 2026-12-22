# shizuku — Shizuku: lets apps use system APIs (with adb or root).
#
# Installs it from izzyondroid (modules/android/repos/izzyondroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/izzyondroid.nix ];

  android.packages.izzyondroid = with pkgs.izzyondroid; [
    moe.shizuku.privileged.api   # Shizuku
  ];
  android.apps."moe.shizuku.privileged.api".backup = true;
}
