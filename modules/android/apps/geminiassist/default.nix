# geminiassist — geminiAssist: Google Gemini's web app.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    io.github.acidefluorhydrique.geminiassist   # geminiAssist
  ];
  android.apps."io.github.acidefluorhydrique.geminiassist".backup = true;
}
