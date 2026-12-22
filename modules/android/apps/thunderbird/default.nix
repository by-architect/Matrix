# thunderbird — Thunderbird: email.
#
# Installs it from fdroid (modules/android/repos/fdroid.nix, imported here) and keeps it up to date; and sets it up as below.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ pkgs, ... }:
{
  imports = [ ../../repos/fdroid.nix ];

  android.packages.fdroid = with pkgs.fdroid; [
    net.thunderbird.android   # Thunderbird
  ];

  android.apps."net.thunderbird.android".battery = "unrestricted";   # gets mail in the background
  android.apps."net.thunderbird.android".backup = true;
}
