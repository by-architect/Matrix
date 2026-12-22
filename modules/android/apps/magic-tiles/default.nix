# magic-tiles — Magic Tiles 3 (com.youmusic.magictiles): a game.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "com.youmusic.magictiles"   # Magic Tiles 3
  ];

  # Backed up with its progress (Google Play has its APK), not the 450 MB of songs it downloads again (Android/data).
  android.apps."com.youmusic.magictiles".backup = { include = [ "data" "deviceData" ]; };
}
