# pmc limited nix-instantiate --eval --strict tests/build-limits-test.nix
let
  evaluate = overrides: (import <nixpkgs/nixos/lib/eval-config.nix> {
    modules = [
      ../matrix/system/matrix/build-limits.nix
      ../modules/system/apps/earlyoom
      overrides
    ];
  }).config;
  defaults = evaluate { };
  daemon = defaults.systemd.services.nix-daemon.serviceConfig;
  early = defaults.services.earlyoom;
  custom = evaluate {
    nix.settings.max-jobs = 1;
    systemd.services.nix-daemon.serviceConfig.MemoryMax = "6G";
    programs.earlyoom = {
      freeSwapThreshold = 30;
      preferPattern = "java";
    };
  };
in
assert defaults.nix.settings.max-jobs == 2 && defaults.nix.settings.cores == 4;
assert daemon.CPUQuota == "800%" && daemon.Nice == 10;
assert daemon.IOWeight == 25 && daemon.IOSchedulingPriority == 7;
assert daemon.MemoryHigh == "25%" && daemon.MemoryMax == "40%" && daemon.MemorySwapMax == "4G";
assert early.freeMemThreshold == 15 && early.freeSwapThreshold == 90;
assert builtins.match (builtins.elemAt early.extraArgs 1) "rustc" != null;
assert builtins.match (builtins.elemAt early.extraArgs 1) "firefox" == null;
assert custom.nix.settings.max-jobs == 1;
assert custom.systemd.services.nix-daemon.serviceConfig.MemoryMax == "6G";
assert custom.services.earlyoom.freeSwapThreshold == 30;
assert builtins.elem "java" custom.services.earlyoom.extraArgs;
true
