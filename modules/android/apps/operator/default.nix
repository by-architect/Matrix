# operator — Operator: lists and stops the apps that use too much.
#
# Installs it from byarchitect (modules/android/repos/byarchitect.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/byarchitect.nix ];

  android.packages.byarchitect = with pkgs.byarchitect; [
    com.byarchitect.operator   # Operator
  ];
  android.apps."com.byarchitect.operator".backup = true;
}
