# emergency-call — com.sddk.emergencycallpapalagi, an emergency call app installed by hand.
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  # Backed up with its APK, which a build installs again on a phone without it, and its data.
  android.apps."com.sddk.emergencycallpapalagi".backup = { apk = true; };
}
