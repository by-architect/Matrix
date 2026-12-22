# claude — Claude, Anthropic's assistant.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.anthropic.claude"   # Claude
  ];

  android.apps."com.anthropic.claude".backup = true;
}
