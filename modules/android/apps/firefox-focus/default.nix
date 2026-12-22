# firefox-focus — Firefox Focus: private browsing.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "org.mozilla.focus"   # Firefox Focus
  ];

  android.apps."org.mozilla.focus".backup = true;
}
