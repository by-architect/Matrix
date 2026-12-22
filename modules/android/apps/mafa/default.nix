# mpd — MAFA (software.indi.android.mpd), the MPD app, from its developer's own server (indi.software).
#
# Installs the APK at its link (modules/android/repos/obtainium.nix, imported here: a url ending in .apk is
# Obtainium's "Direct APK link", which needs a Nixup newer than 0.1.8), signed with indi.software's key; then the app
# updates itself (installUnknownApps below), and Nixup never takes a newer one back. No newer APK is looked for: a
# new link here is the update. The newest is at
# https://updates.indi.software/latest?app_id=software.indi.android.mpd&chan=release&sdk=36 (its file_name, under
# https://updates.indi.software/download/).
#
# Use it: import it in a phone's hosts/<name>/default.nix. Or run MPD from Nix instead, with
# modules/android/services/mpd: not both, as both want port 6600.
{ ... }:
{
  imports = [ ../../repos/obtainium.nix ];

  android.packages.obtainium = [
    {
      id = "software.indi.android.mpd";       # package name
      url = "https://updates.indi.software/download/MAFA-standalone-release.837.apk";   # its APK (3.2.3)
      signer = "E4:ED:53:4F:0F:5F:91:12:FA:CA:6B:29:8D:A3:11:C3:C9:35:A2:8F:5A:4A:08:80:22:DB:5C:45:CB:31:D6:5E";   # indi.software's key: others refused
    }
  ];
  android.apps."software.indi.android.mpd".access.installUnknownApps = true;   # its own updates
  android.apps."software.indi.android.mpd".backup = true;
}
