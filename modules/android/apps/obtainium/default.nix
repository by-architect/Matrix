# obtainium — Obtainium: installs and updates apps from their developers' own releases.
#
# Installs it from its GitHub releases (as Obtainium itself does: modules/android/repos/obtainium.nix, imported here),
# signed with its developer's key alone, and keeps it up to date.
#
# Use it: import it in a phone's hosts/<name>/default.nix.
{ ... }:
{
  imports = [ ../../repos/obtainium.nix ];

  android.packages.obtainium = [
    {
      id = "dev.imranr.obtainium";                # package name
      url = "https://github.com/ImranR98/Obtainium";   # where its releases are
      apkFilter = "^(?!.*fdroid)";                # which APK: names without "fdroid"
      signer = "B3:53:60:1F:6A:1D:5F:D6:60:3A:E2:F5:0B:E8:0C:F3:01:36:7B:86:B6:AB:8B:1F:66:24:3D:A9:6C:D5:73:62";   # its key: others refused
      prerelease = false;                         # true: pre-releases too
    }
  ];
  android.apps."dev.imranr.obtainium".backup = true;
}
