# wizestream — WizeStream: a NewPipe-based streaming app.
#
# Installs it from izzyondroid (modules/android/repos/izzyondroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/izzyondroid.nix ];

  android.packages.izzyondroid = with pkgs.izzyondroid; [
    org.wisso.newpipematerial   # WizeStream
  ];
  android.apps."org.wisso.newpipematerial".backup = true;
}
