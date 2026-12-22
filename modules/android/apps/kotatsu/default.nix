# kotatsu — Kotatsu: a manga reader, installed by hand (no repository here has it).
#
# Installs nothing: sets the app up as below where the phone has it (a phone without it is told, and skips it).
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  # Backed up with its APK, which a build installs again on a phone without it, and its data (its library and
  # history).
  android.apps."org.koitharu.kotatsu".backup = { apk = true; };
}
