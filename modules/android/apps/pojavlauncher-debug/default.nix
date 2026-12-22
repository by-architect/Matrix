# pojavlauncher-debug — PojavLauncher (net.kdt.pojavlaunch.debug): Minecraft Java, a debug build installed by hand.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  # Backed up with its APK, which a build installs again on a phone without it, and its data (its game folder,
  # worlds included).
  android.apps."net.kdt.pojavlaunch.debug".backup = { apk = true; };
}
