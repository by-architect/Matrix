# Omalauncher provides a programmable Android home screen.
#
# Use it: imports = [ ../../modules/android/apps/omalauncher ];
{ ... }:
{
  imports = [ ../../repos/obtainium.nix ];

  android.packages.obtainium = [
    {
      id = "dev.omalauncher";
      url = "https://github.com/SimonSchubert/omalauncher";
      apkFilter = "^omalauncher-[0-9]+([.][0-9]+)*[.]apk$";
      # Developer certificate verified against the v2.5.0 release.
      signer = "5A:1D:CC:F2:3E:C0:28:76:B7:08:BA:90:98:F5:45:9C:C7:2D:6A:AA:A0:4B:14:F4:0D:F1:48:F3:70:E5:3D:BB";
      prerelease = false;
    }
  ];

  android.apps."dev.omalauncher".defaultFor = [ "home" ];
}
