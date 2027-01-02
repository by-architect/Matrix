# Check both launchers with Nixup, without a phone or the private host settings.
{ inputs ? (builtins.getFlake (toString ../.)).inputs }:
let
  lib = import "${toString inputs.nixpkgs}/lib";
  app = ../modules/android/apps/omalauncher;
  preset = app + "/logos.nix";
  fallback = ../modules/android/apps/kvaesitso;
  id = "dev.omalauncher";
  old = "de.mm20.launcher2.release";
  repos = {
    fdroid.de.mm20.launcher2.release = { _repo = "fdroid"; _id = old; };
    fdroid.app.rufin.rufin = { _repo = "fdroid"; _id = "app.rufin.rufin"; };
    byarchitect.com.byarchitect.linkstow = { _repo = "byarchitect"; _id = "com.byarchitect.linkstow"; };
  };
  evaluate = modules: (import "${toString inputs.nixup}/nix/eval.nix" {
    inherit lib modules;
    specialArgs.pkgs = repos;
  }).config;
  # Earlier builds saved null for each field. Matrix drops those values
  # but still passes the empty homeLocation group to Nixup.
  registry = import ../matrix/helpers/config-modules.nix { inherit lib; hostName = "logos"; system = "android"; };
  path = "modules/android/apps/omalauncher/logos.nix";
  saved = registry.configure (_: ref: ref) path {
    enabled = true;
    options.programs.omalauncher.homeLocation = {
      name = null; latitude = null; longitude = null; timeZone = null;
    };
  } { };
  istanbul = { name = "Istanbul"; latitude = 41.01; longitude = 28.98; timeZone = "Europe/Istanbul"; };
  # Evaluate the actual service profile as well as the unpaired launcher.
  paired = (import "${toString inputs.nixup}/nix/eval.nix" {
    inherit lib;
    inherit (inputs) nixpkgs;
    modules = [ preset saved {
      nixpkgs.overlays = [ (_: _: repos) ];
      android.backup = {
        repository = "/storage/emulated/0/Backup";
        passwordFile = "/data/adb/nixup/secrets/test-password";
      };
      services.caldav = {
        enable = true;
        accounts.nextcloud = {
          url = "https://example.invalid/remote.php/dav";
          userName = "example";
          passwordFile = "/data/adb/nixup/secrets/caldav-nextcloud";
        };
      };
    } ];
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
  "omalauncher/widgets/logos-apps.owl" "omalauncher/widgets/logos-entry.owl"
  "omalauncher/widgets/logos-matrix.owl"
  "omalauncher/widgets/logos-search.owl" "omalauncher/widgets/logos.owl"
];
assert lib.all (file: file.text == cfg.programs.omalauncher.files.${lib.removePrefix "omalauncher/" file.target}) files;
assert !(cfg.systemd.services ? logos-tasks);
assert paired.system.build.profile.android.units.logos-control.stateDirectories == [ "logos-control" ];
assert paired.system.build.profile.android.units.logos-control.directoryModes.State == "0700";
assert paired.system.build.profile.android.derivations != [ ];
assert (builtins.fromJSON (builtins.unsafeDiscardStringContext paired.environment.etc."logos-tasks/today.json".text)).location == istanbul;
assert cfg.programs.omalauncher.homeLocation == istanbul;
assert (registry.defaults path).programs.omalauncher.homeLocation == istanbul;
assert (evaluate [ preset { programs.omalauncher.homeLocation.name = "İstanbul"; } ]).programs.omalauncher.homeLocation
  == istanbul // { name = "İstanbul"; };
assert lib.hasInfix "18763/today" paired.programs.omalauncher.files."widgets/logos-apps.owl";
assert launcherFiles paired == files;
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
