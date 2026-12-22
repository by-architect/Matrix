# omni-browser — Omni Browser (com.rebelroot.omni): a web browser.
#
# Installs it from its GitHub releases (modules/android/repos/obtainium.nix, imported here) and keeps it up to date;
# its data (bookmarks, history and open tabs) is backed up. Neither F-Droid nor IzzyOnDroid has it.
# Its releases are signed with another key than Google Play's, so they cannot update a copy from Google Play, and a
# build stops while the phone has one. To move it: let it be backed up (su -c nixup-backup now com.rebelroot.omni),
# uninstall it; the next build installs it from its releases and brings its data back from the backup.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/obtainium.nix ];

  android.packages.obtainium = [
    {
      id = "com.rebelroot.omni";                  # package name
      url = "https://github.com/REBEL-ROOT/omni-browser";   # where its releases are
      apkFilter = "-aarch64\\.apk$";              # which APK: the arm64 one (also arm and universal)
      signer = "25:4A:CC:E5:6A:F4:21:30:7F:C6:2E:F0:7A:10:9D:F6:A6:C3:5C:D5:1A:27:97:4F:CD:45:40:C8:96:59:2E:3E";   # its key: others refused
      prerelease = false;                         # true: pre-releases too
    }
  ];
}
