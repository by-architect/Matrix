# Check both launchers with Nixup, without a phone or the private host settings.
{ inputs ? (builtins.getFlake (toString ../.)).inputs }:
let
  lib = import "${toString inputs.nixpkgs}/lib";
  app = ../modules/android/apps/omalauncher;
  fallback = ../modules/android/apps/kvaesitso;
  id = "dev.omalauncher";
  old = "de.mm20.launcher2.release";
  evaluate = modules: (import "${toString inputs.nixup}/nix/eval.nix" {
    inherit lib modules;
    specialArgs.pkgs.fdroid.de.mm20.launcher2.release = { _repo = "fdroid"; _id = old; };
  }).config;
  host = import ../hosts/logos { inherit lib; config = cfg; pkgs = {}; inputs = {}; hostName = "logos"; };
  cfg = evaluate [
    {
      imports = builtins.filter (path: path == app || path == fallback) host.imports;
      android = {
        inherit (host.android) apps strict;
        backup = {
          inherit (host.android.backup) apps;
          repository = "/storage/emulated/0/Backup";
          passwordFile = "/data/adb/nixup/secrets/test-password";
        };
      };
    }
  ];
  phone = cfg.system.build.profile.android;
  release = lib.head phone.packages.obtainium;
in
assert (evaluate [ app ]).system.build.profile.android.apps.${id}.defaultFor == [ "home" ];
assert phone.apps.${id}.defaultFor == [ "home" ];
assert (phone.apps.${old}.defaultFor or []) == [];
assert phone.packages.fdroid == [ old ];
assert phone.strict != null && lib.all (name: lib.elem name cfg.android.backup.apps) [ id old ];
assert release.id == id && !release.prerelease && phone.settings.obtainium.autoupdatePackages;
assert release.signer == "5a1dccf23ec02876b708ba9098f5459cc72d6aaaa04b14f40df148f370e53dbb";
assert builtins.match release.apkFilter "omalauncher-2.5.0.apk" != null;
assert builtins.match release.apkFilter "omaracle-1.0.0.apk" == null;
true
