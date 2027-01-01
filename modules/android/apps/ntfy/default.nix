# ntfy — ntfy: push notifications from the servers and scripts, and UnifiedPush for apps like Element.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
# A phone with Nixup needs no ntfy app: Nixup's own services.ntfy listens to topics and is a UnifiedPush distributor
# too (unifiedPush.enable). Don't use both as distributors at once.
#
# Use it: matrix config <phone> modules/android/apps/ntfy.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    io.heckel.ntfy   # ntfy
  ];

  android.apps."io.heckel.ntfy".battery = "unrestricted";   # keeps its connection in the background
  android.apps."io.heckel.ntfy".backup = true;
}
