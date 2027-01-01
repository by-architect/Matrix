# Check both launchers with Nixup, without a phone or the private host settings.
{ inputs ? (builtins.getFlake (toString ../.)).inputs }:
let
  lib = import "${toString inputs.nixpkgs}/lib";
  app = ../modules/android/apps/omalauncher;
  preset = app + "/logos.nix";
  fallback = ../modules/android/apps/kvaesitso;
  id = "dev.omalauncher";
  old = "de.mm20.launcher2.release";
  evaluate = modules: (import "${toString inputs.nixup}/nix/eval.nix" {
    inherit lib modules;
    specialArgs.pkgs.fdroid.de.mm20.launcher2.release = { _repo = "fdroid"; _id = old; };
    specialArgs.pkgs.fdroid.app.rufin.rufin = { _repo = "fdroid"; _id = "app.rufin.rufin"; };
    specialArgs.pkgs.byarchitect.com.byarchitect.linkstow = { _repo = "byarchitect"; _id = "com.byarchitect.linkstow"; };
  }).config;
  cfg = evaluate [
    {
      # A migrated phone may already list Kvaesitso as a separate module.
      imports = [ fallback preset ];
      android = {
        strict = { enable = true; keep = []; };
        backup = {
          apps = lib.concatMap (map (a: if builtins.isString a then a else a._id or a.id))
            (lib.attrValues cfg.android.packages);
          repository = "/storage/emulated/0/Backup";
          passwordFile = "/data/adb/nixup/secrets/test-password";
        };
      };
    }
  ];
  phone = cfg.system.build.profile.android;
  release = lib.head phone.packages.obtainium;
  launcherFiles = settings: builtins.filter
    (file: lib.hasPrefix "omalauncher/" file.target)
    (settings.system.build.profile.android.etc or []);
  standalone = evaluate [ app ];
  files = launcherFiles cfg;
  withFiles = entries: evaluate [ app { programs.omalauncher.files = entries; } ];
  example = {
    "widgets/sample.owl" = "sample";
    "home/layout.toml" = "layout";
    "style/style.toml" = "style";
  };
  rejected = name: !(builtins.tryEval (builtins.deepSeq
    (withFiles { ${name} = "unsupported"; }).programs.omalauncher.files true)).success;
in
assert standalone.system.build.profile.android.apps.${id}.defaultFor == [ "home" ];
assert launcherFiles standalone == [];
assert lib.all (name: (withFiles example).environment.etc."omalauncher/${name}".text == example.${name})
  (builtins.attrNames example);
assert lib.all rejected [ "../a" "widgets/../test.owl" "/widgets/file.owl" "home/other.toml" ];
assert lib.sort builtins.lessThan (map (file: file.target) files) == [
  "omalauncher/home/layout.toml" "omalauncher/style/style.toml"
  "omalauncher/widgets/logos-apps.owl" "omalauncher/widgets/logos-matrix.owl"
  "omalauncher/widgets/logos-search.owl" "omalauncher/widgets/logos.owl"
];
assert lib.all (file: file.text == cfg.programs.omalauncher.files.${lib.removePrefix "omalauncher/" file.target}) files;
assert !(cfg.systemd.services ? logos-tasks);
assert phone.apps.${id}.defaultFor == [ "home" ];
assert (phone.apps.${old}.defaultFor or []) == [];
assert lib.sort builtins.lessThan phone.packages.fdroid == [ "app.rufin.rufin" old ];
assert phone.packages.byarchitect == [ "com.byarchitect.linkstow" ];
assert phone.strict != null && lib.all (name: lib.elem name cfg.android.backup.apps) [ id old ];
assert release.id == id && !release.prerelease && phone.settings.obtainium.autoupdatePackages;
assert release.signer == "5a1dccf23ec02876b708ba9098f5459cc72d6aaaa04b14f40df148f370e53dbb";
assert builtins.match release.apkFilter "omalauncher-2.5.0.apk" != null;
assert builtins.match release.apkFilter "omaracle-1.0.0.apk" == null;
true
