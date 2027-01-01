# Linkstow from the ByArchitect repository.
# Use it: imports = [ ../../modules/android/apps/linkstow ];
{ pkgs, ... }:
{
  imports = [ ../../repos/byarchitect.nix ];
  android.packages.byarchitect = [ pkgs.byarchitect.com.byarchitect.linkstow ];
}
