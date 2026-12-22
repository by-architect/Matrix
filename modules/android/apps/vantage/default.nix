# vantage — Vantage (com.byarchitect.vantage), installed by hand (a build of its own project).
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  # Backed up with its APK, which a build installs again on a phone without it, and its data.
  android.apps."com.byarchitect.vantage".backup = { apk = true; };
}
