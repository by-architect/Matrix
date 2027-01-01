# Omalauncher provides a programmable Android home screen.
#
# Use it: imports = [ ../../modules/android/apps/omalauncher ];
{ config, lib, ... }:
let
  validName = name:
    builtins.elem name [ "home/layout.toml" "style/style.toml" ]
    || builtins.match "widgets/[A-Za-z0-9_-][A-Za-z0-9_.-]*[.]owl" name != null;
in
{
  imports = [ ../../repos/obtainium.nix ];

  options.programs.omalauncher.files = lib.mkOption {
    type = lib.types.addCheck (lib.types.attrsOf lib.types.str)
      (files: lib.all validName (builtins.attrNames files));
    default = { };
    description = ''
      Stage Omalauncher files under /etc/omalauncher in Nixup.
      Use widgets/<name>.owl, home/layout.toml or style/style.toml.
      Android keeps the launcher's own files in a separate app directory.
    '';
  };

  # Keep the source files in the profile, separate from the app's mutable data.
  config.environment.etc = lib.mapAttrs'
    (name: text: lib.nameValuePair "omalauncher/${name}" { inherit text; })
    config.programs.omalauncher.files;

  config.android.packages.obtainium = [
    {
      id = "dev.omalauncher";
      url = "https://github.com/SimonSchubert/omalauncher";
      apkFilter = "^omalauncher-[0-9]+([.][0-9]+)*[.]apk$";
      # Developer certificate verified against the v2.5.0 release.
      signer = "5A:1D:CC:F2:3E:C0:28:76:B7:08:BA:90:98:F5:45:9C:C7:2D:6A:AA:A0:4B:14:F4:0D:F1:48:F3:70:E5:3D:BB";
      prerelease = false;
    }
  ];

  config.android.apps."dev.omalauncher".defaultFor = [ "home" ];
}
