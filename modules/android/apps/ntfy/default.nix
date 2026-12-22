# ntfy — ntfy: push notifications from the servers and scripts, and UnifiedPush for apps like Element.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
# A phone with Nixup needs no ntfy app: Nixup's own services.ntfy listens to topics and is a UnifiedPush distributor
# too (unifiedPush.enable), as logos has it (hosts/logos, section 5). Don't use both as distributors at once.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    io.heckel.ntfy   # ntfy
  ];

  android.apps."io.heckel.ntfy".battery = "unrestricted";   # keeps its connection in the background
  android.apps."io.heckel.ntfy".backup = true;
}
