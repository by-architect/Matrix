# todoman — the `todo` task list in the terminal.
#
# How it works:
#   1. Reads the tasks vdirsyncer copies from Nextcloud. Each subfolder of
#      calendarPath is one list. (khal shows only events, not tasks.)
#   2. Writes ~/.config/todoman/config.py from the options below.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/todoman ];
{ config, options, pkgs, lib, ... }:
let
  cfg = config.programs.todoman;
  # Only used to default calendarPath to vdirsyncer's folder (khal does the
  # same), so the three apps read the same place.
  vdirsyncerCfg = config.programs.vdirsyncer;
  # Our vdirsyncer app is imported (home-manager has a programs.vdirsyncer of
  # its own, so look for one of ours: calendarPath).
  hasVdirsyncer = lib.hasAttrByPath [ "programs" "vdirsyncer" "calendarPath" ] options;
  # todoman runs this file as Python: each line is a Python assignment, so
  # keep the quotes exactly as they are.
  configFile = pkgs.writeText "todoman-config.py" ''
    path = "${cfg.calendarPath}/*"
    date_format = "${cfg.dateFormat}"
    time_format = "${cfg.timeFormat}"
    default_list = "${cfg.defaultList}"
    default_command = "${cfg.defaultCommand}"
    humanize = ${if cfg.humanize then "True" else "False"}
    cache_path = "${cfg.cachePath}"
  '';
in
{
  options.programs.todoman = {
    calendarPath = lib.mkOption {
      type = lib.types.str;
      default =
        if hasVdirsyncer
        then vdirsyncerCfg.calendarPath
        else "${config.xdg.dataHome}/calendars";
      defaultText = lib.literalExpression ''
        vdirsyncer's calendarPath when the vdirsyncer app is imported,
        otherwise "''${config.xdg.dataHome}/calendars"
      '';
      description = ''
        Folder todoman reads tasks from.

        Defaults to the folder vdirsyncer syncs into. A "/*" is added when
        the config is written, so each subfolder is one task list.
      '';
    };
    defaultList = lib.mkOption {
      type = lib.types.str;
      default = "main";
      description = ''
        The list new tasks go to when no list is named.

        Must match a subfolder name under calendarPath once vdirsyncer has
        synced. Like khal's defaultCollection.
      '';
    };
    defaultCommand = lib.mkOption {
      type = lib.types.str;
      default = "list";
      description = ''
        What `todo` does when run with no subcommand.

        "list" shows the open tasks.
      '';
    };
    dateFormat = lib.mkOption {
      type = lib.types.str;
      default = "%Y-%m-%d";
      description = ''
        How dates are shown, as a strftime format.

        It must not include a time, or todoman refuses the config.
      '';
    };
    timeFormat = lib.mkOption {
      type = lib.types.str;
      default = "%H:%M";
      description = ''
        How times are shown, as a strftime format.

        It must not include a date, or todoman refuses the config.
      '';
    };
    humanize = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Show due dates as "in 3 days" instead of a fixed date.

        Off by default, so the output is exact and easy to search.
      '';
    };
    cachePath = lib.mkOption {
      type = lib.types.str;
      default = "${config.xdg.cacheHome}/todoman/cache.sqlite3";
      description = ''
        Where todoman keeps its task cache (an SQLite file).

        Safe to delete: todoman rebuilds it on the next run.
      '';
    };
  };
  config = {
    home.packages = [ cfg.package ];
    # Read-only symlink into the store: todoman only reads this file.
    home.file.".config/todoman/config.py".source = configFile;
    # cachePath's directory is written by todoman itself on every run — make
    # sure the directory exists, but never manage the cache file.
    home.activation.todomanDirs =
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        $DRY_RUN_CMD mkdir -p $VERBOSE_ARG "$(dirname "${cfg.cachePath}")"
      '';
  };
}
