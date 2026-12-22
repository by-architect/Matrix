# earlyoom — closes the biggest memory user before the machine freezes.
#
# How it works:
#   1. Watches free memory and swap. When both run low, it asks the biggest
#      program to quit, and kills it if memory gets lower still.
#   2. Picks apps that are easy to reopen first (preferPattern) and spares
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
      default = 10;
      description = ''
        Percent of free memory at which earlyoom starts closing programs.

        Below it, the biggest program is asked to quit (SIGTERM); at half of
        it, the program is killed (SIGKILL). A percent means the same on every
        machine: on a 16GB laptop, 10% is about 1.6GB.
      '';
    };

    freeSwapThreshold = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 10;
      description = ''
        Percent of free swap at which earlyoom starts closing programs.

        Memory and swap must both be below their limits before anything is
        closed. A machine with full swap is about to become unusable: it
        spends its time waiting on the disk.
      '';
    };

    preferPattern = lib.mkOption {
      type = lib.types.str;
      default = "(^|/)(zen|firefox|chromium|chrome|electron|java|node|steam)$";
      description = ''
        Programs to close first: a pattern matched on the process name.

        Passed as earlyoom's `--prefer` (a POSIX extended regex). These can be
        reopened without losing much: a browser restores its tabs, an IDE its
        project. If none of them is running, earlyoom still closes the biggest
        program.
      '';
    };

    avoidPattern = lib.mkOption {
      type = lib.types.str;
      default = "(^|/)(Hyprland|quickshell|dms|ghostty|tmux|sshd|systemd|dbus-broker|greetd)$";
      description = ''
        Programs to close last: a pattern matched on the process name.

        Passed as earlyoom's `--avoid` (a POSIX extended regex). This is the
        important half: killing Hyprland closes every window, which is worse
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

      # Never add -g (kill the victim's whole process group): every app
      # started from Hyprland shares the session's process group, so -g
      # logs you out. It was tried.
      extraArgs =
        lib.optionals (cfg.preferPattern != "") [ "--prefer" cfg.preferPattern ]
        ++ lib.optionals (cfg.avoidPattern != "") [ "--avoid" cfg.avoidPattern ];
    };
  };
}
