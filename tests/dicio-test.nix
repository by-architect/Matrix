# Evaluate the app and the relevant part of Logos with the pinned Nixup.
# DICIO_APK points at the signed release on the builder. No phone or vault.
{ inputs ? (builtins.getFlake (toString ../.)).inputs }:
let
  lib = import "${toString inputs.nixpkgs}/lib";
  app = ../modules/android/apps/dicio;
  release = builtins.fromJSON (builtins.readFile (app + "/release.json"));
  host = import ../hosts/logos { inherit lib; config = cfg; pkgs = {}; inputs = {}; hostName = "logos"; };
  # Limit Nixup to its app options and profile builder. Other phone settings
  # depend on repository indexes from the device.
  options = args: (import "${toString inputs.nixup}/nix/options.nix" (args // { inherit lib; })) // {
    imports = [ "${toString inputs.nixup}/nix/build.nix" ];
  };
  evaluate = modules: (lib.evalModules {
    modules = modules ++ [ options { _module.args.pkgs = {}; } ];
  }).config;
  cfg = evaluate [
    app
    { android.strict = host.android.strict; }
  ];
  phone = cfg.system.build.profileData.android;
  id = "com.byarchitect.dicio";
  apk = phone.nixApks.${id};
  standalone = evaluate [ app { programs.dicio.apk = builtins.getEnv "DICIO_APK"; } ];
in
assert builtins.elem app host.imports;
assert !(builtins.elem ../modules/android/apps/dicio-debug host.imports);
assert builtins.all (check: check.assertion) cfg.assertions && cfg.warnings == [];
assert phone.strict != null && !(builtins.elem "${id}.debug" phone.strict.keep);
assert phone.packages == { nix = [ id ]; };
assert builtins.elem id host.android.backup.apps;
assert lib.hasSuffix "-${release.asset}" apk;
# Nixup uses the context to include the file in the transfer to the phone.
assert (builtins.getContext apk).${builtins.unsafeDiscardStringContext apk}.path;
assert standalone.system.build.profileData.android.nixApks == phone.nixApks;
true
