# yandex-maps — Yandex Maps.
#
# Installs it from playstore (modules/android/repos/playstore.nix, imported here) and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/playstore.nix ];

  android.packages.playstore = [
    "ru.yandex.yandexmaps"   # Yandex Maps
  ];

  android.apps."ru.yandex.yandexmaps".backup = true;
}
