# Render just the phone service using the project's Nixup and no vault.
{ inputs ? (builtins.getFlake (toString ../.)).inputs }:
let
  lib = import "${toString inputs.nixpkgs}/lib";
  logos = import ../hosts/logos { inherit lib; config = {}; pkgs = {}; inputs = {}; hostName = "logos"; };
  render = settings: (lib.evalModules {
    modules = [
      "${toString inputs.nixup}/nix/units.nix"
      ../modules/android/services/daily-reboot
      {
        options.systemd.packages = lib.mkOption { default = []; };
        options.users.users = lib.mkOption { default = {}; };
        options.system.build = lib.mkOption { type = lib.types.attrs; };
        options.assertions = lib.mkOption { type = lib.types.listOf lib.types.attrs; };
        options.warnings = lib.mkOption { type = lib.types.listOf lib.types.str; };
      }
      {
        _module.args.pkgs = {
          python3 = "/python";
          bash = "/bash";
          writeText = name: text: assert text != ""; "/test/" + name;
        };
        services.daily-reboot = settings;
      }
    ];
  }).config;
  cfg = render logos.services.daily-reboot;
  unit = cfg.system.build.units.daily-reboot;
  checkTime = value: (render { enable = true; time = value; }).services.daily-reboot.time;
in
assert builtins.elem ../modules/android/services/daily-reboot logos.imports;
assert (render {}).system.build.units == {};
assert (render { enable = true; }).services.daily-reboot.time == "03:00";
assert checkTime "00:00" == "00:00" && checkTime "23:59" == "23:59";
assert builtins.all (value: !(builtins.tryEval (checkTime value)).success) [ "03:60" "24:00" "3.00" "03:00 extra" ];
assert cfg.assertions == [] && cfg.warnings == [];
assert unit.wanted && unit.stateDirectories == [ "daily-reboot" ];
assert unit.start == [ { command = "/python/bin/python3 -I -u /test/daily-reboot.py 03:00"; } ];
true
