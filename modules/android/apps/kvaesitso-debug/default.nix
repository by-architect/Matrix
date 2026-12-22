# kvaesitso-debug — Kvaesitso (de.mm20.launcher2.debug): a debug build of the launcher, installed by hand (the release is modules/android/apps/kvaesitso).
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  # Backed up with its APK, which a build installs again on a phone without it, and its data (its settings).
  android.apps."de.mm20.launcher2.debug".backup = { apk = true; };
}
