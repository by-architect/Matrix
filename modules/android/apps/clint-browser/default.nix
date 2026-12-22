# clint-browser — Clint Browser: a web browser.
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
      id = "com.jhaiian.clint";               # package name
      url = "https://github.com/jhaiian/ClintBrowser";   # where its releases are
      apkFilter = "-arm64-v8a\\.apk$";           # which APK: the arm64 build
      signer = "A9:03:88:2D:F5:B6:F1:65:30:9D:D9:D5:61:48:15:46:D5:49:60:23:A0:6A:4C:92:0B:31:4E:EA:AB:98:07:9E";   # its key: others refused
      prerelease = false;                         # true: pre-releases too
    }
  ];
  android.apps."com.jhaiian.clint".backup = true;
}
