# earlyoom — closes the biggest memory user before the machine freezes.
#
# How it works:
#   1. Watches free memory and swap. When both run low, it asks the biggest
#      program to quit, and kills it if memory gets lower still.
#   2. Prefers compiler workers (preferPattern) and tries to spare
#      the desktop, terminal and SSH (avoidPattern).
#   3. Shows a desktop notification when it closed something.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/earlyoom ];
{ config, lib, ... }:

let
  cfg = config.programs.earlyoom;
in
{
  options.programs.earlyoom = {
    freeMemThreshold = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 15;
      description = ''
        Available RAM threshold in percent for closing programs.

        Both memory and swap must cross their thresholds for SIGTERM.
        At half of both thresholds earlyoom uses SIGKILL.
      '';
    };

    freeSwapThreshold = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 90;
      description = ''
        Free swap threshold in percent for closing programs.

        A high free swap threshold lets earlyoom act before a large swap
        device fills up, provided available memory is also low.
      '';
    };

    preferPattern = lib.mkOption {
      type = lib.types.str;
      default = "(^|/)(rustc|cc1|cc1plus|clang([+][+])?(-[0-9]+)?|ld|ld[.]lld|lld|rust-lld|lto1)$";
      description = ''
        Programs to close first: a pattern matched on the process name.

        Passed as earlyoom's `--prefer` (a POSIX extended regex). Closing
        a compiler or linker can fail a build. Other processes can still
        be selected when memory is low.
      '';
    };

    avoidPattern = lib.mkOption {
      type = lib.types.str;
      default = "(^|/)(Hyprland|niri|umbriel|quickshell|dms|ghostty|tmux|sshd|systemd|dbus-broker|greetd)$";
      description = ''
        Programs to close last: a pattern matched on the process name.

        Passed as earlyoom's `--avoid` (a POSIX extended regex). This is the
        important half: killing the compositor closes every window, which is worse
        than the freeze, and losing tmux or SSH makes the machine unreachable.
        If nothing else is left, earlyoom still closes one of these.
      '';
    };

    enableNotifications = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Show a desktop notification when a program was closed.

        Without it an app just vanishes and nothing says why. This turns on
        `services.systembus-notify`, through which any local user could send
        notifications; fine on these single-user machines.
      '';
    };

    reportInterval = lib.mkOption {
      type = lib.types.int;
      default = 0;
      description = ''
        Seconds between routine memory reports in the journal; 0 is off.

        The earlyoom default is one an hour, which only says nothing happened.
        A program being closed is always logged.
      '';
    };
  };

  config = {
    services.earlyoom = {
      enable = true;
      inherit (cfg) freeMemThreshold freeSwapThreshold enableNotifications reportInterval;

      # Never add -g (kill the whole process group). An app
      # can share a group with the desktop. Killing that group can log you out.
      extraArgs =
        lib.optionals (cfg.preferPattern != "") [ "--prefer" cfg.preferPattern ]
        ++ lib.optionals (cfg.avoidPattern != "") [ "--avoid" cfg.avoidPattern ];
    };
  };
}
