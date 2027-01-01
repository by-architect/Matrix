# Rufin from F-Droid.
# Use it: imports = [ ../../modules/android/apps/rufin ];
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];
  android.packages.fdroid = [ pkgs.fdroid.app.rufin.rufin ];
}
