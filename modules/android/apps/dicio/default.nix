# dicio — install the signed DicioAndroid voice client from its private release.
#
# Use it: imports = [ ../../modules/android/apps/dicio ];
# The builder supplies DICIO_APK. For a standalone Nixup build, set
# programs.dicio.apk to a local copy of the APK named in release.json.
{ config, lib, ... }:
let
  release = builtins.fromJSON (builtins.readFile ./release.json);
  source = builtins.getEnv "DICIO_APK";
in
{
  options.programs.dicio.apk = lib.mkOption {
    type = lib.types.path;
    default = if source != "" then source else
      throw "Dicio needs ${release.asset} on the builder. Set programs.dicio.apk or DICIO_APK.";
    defaultText = lib.literalExpression ''builtins.getEnv "DICIO_APK"'';
    description = "The signed release APK on the computer building the phone.";
  };

  # Nixup sends this exact file with the profile. The phone needs no GitHub login.
  config.android.packages.nix = [
    {
      id = "com.byarchitect.dicio";
      apk = builtins.path {
        path = config.programs.dicio.apk;
        name = release.asset;
        inherit (release) sha256;
        recursive = false;
      };
    }
  ];
}
