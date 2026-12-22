# candy-browser — Candy Browser (once Material Browser, dev.sk2andy.materialbrowser): a web browser.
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
      id = "dev.sk2andy.materialbrowser";     # package name
      url = "https://github.com/sk2andy/candy-browser";   # where its releases are
      apkFilter = "-arm64-v8a-release\\.apk$";   # which APK: the arm64 build (its foss build is another app)
      signer = "E6:50:82:D2:93:03:92:90:B2:4B:6E:F6:89:99:6C:F4:2F:8E:8B:61:96:6A:2E:BE:4F:49:D9:F8:E4:86:B7:D3";   # its key: others refused
      prerelease = false;                         # true: pre-releases too
    }
  ];
  android.apps."dev.sk2andy.materialbrowser".backup = true;
}
