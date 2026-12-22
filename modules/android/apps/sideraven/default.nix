# sideraven — Sideraven: a web browser.
#
# Installs it from its GitHub releases (modules/android/repos/obtainium.nix, imported here), signed with the key of
# the copy that was on the phone, so it updates that copy in place; and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/obtainium.nix ];

  android.packages.obtainium = [
    {
      id = "app.sideraven.browser";           # package name
      url = "https://github.com/Dweep4269/sideraven";   # where its releases are
      apkFilter = "-arm64-v8a\\.apk$";           # which APK: the arm64 build
      signer = "8F:D7:0E:28:D8:B8:14:80:D5:AA:D6:E6:95:C6:E0:96:2B:35:33:A1:34:56:62:17:E7:AE:E9:7A:B1:B7:A9:6C";   # its key: others refused
      prerelease = false;                         # true: pre-releases too
    }
  ];
  android.apps."app.sideraven.browser".backup = true;
}
