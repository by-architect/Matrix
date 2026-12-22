# khal — a calendar in the terminal, reading the calendars vdirsyncer syncs.
#
# How it works:
#   1. Writes ~/.config/khal/config. Every calendar folder under
#      calendarPath is found on its own.
#   2. calendarPath follows vdirsyncer's folder when vdirsyncer is on.
#   3. The time zone follows the machine's time zone.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/khal ];
{ config, options, pkgs, lib, osConfig ? { }, ... }:
let
  cfg = config.programs.khal;
  # Only used to default calendarPath to vdirsyncer's folder, so the two
  # apps cannot point at different folders.
  vdirsyncerCfg = config.programs.vdirsyncer;
  # Our vdirsyncer app is imported (home-manager has a programs.vdirsyncer of
  # its own, so look for one of ours: calendarPath).
  hasVdirsyncer = lib.hasAttrByPath [ "programs" "vdirsyncer" "calendarPath" ] options;
  configFile = pkgs.writeText "khal-config" ''
    [calendars]
    [[${cfg.calendarName}]]
    path = ${cfg.calendarPath}/*
    type = discover

    [locale]
    local_timezone = ${cfg.timezone}
    default_timezone = ${cfg.timezone}
    timeformat = %H:%M
    dateformat = %Y-%m-%d
    longdateformat = %Y-%m-%d
    datetimeformat = %Y-%m-%d %H:%M
    longdatetimeformat = %Y-%m-%d %H:%M
    firstweekday = 0

    [default]
    default_calendar = ${cfg.defaultCollection}

    [sqlite]
    path = ${cfg.dbPath}
  '';
in
{
  options.programs.khal = {
    calendarName = lib.mkOption {
      type = lib.types.str;
      default = "nextcloud";
      description = ''
        A label for the calendar group in khal's config; cosmetic only.

        Each calendar is named after its own folder (e.g. "personal"),
        not after this label. The name that must match a real folder is
        defaultCollection.
      '';
    };
    defaultCollection = lib.mkOption {
      type = lib.types.str;
      default = "personal";
      description = ''
        The calendar `khal new` uses when none is given.

        Must match the name of a calendar folder under calendarPath, after
        vdirsyncer has synced. Run `khal printcalendars` to see the names.
      '';
    };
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
        The folder khal reads events from.

        Defaults to the folder vdirsyncer syncs into, so a host that turns on
        both does not repeat the path.
      '';
    };
    timezone = lib.mkOption {
      type = lib.types.str;
      default =
        let tz = osConfig.time.timeZone or null;
        in if tz != null then tz else "UTC";
      defaultText = lib.literalExpression "the system time zone (time.timeZone), else \"UTC\"";
      description = ''
        Time zone for events, e.g. "Europe/Istanbul".

        Follows the machine's own time zone (time.timeZone).
      '';
    };
    dbPath = lib.mkOption {
      type = lib.types.str;
      default = "${config.xdg.dataHome}/khal/khal.db";
      description = "Path to khal's own sqlite cache of parsed events.";
    };
  };
  config = {
    home.packages = [ cfg.package ];
    # Read-only symlink into the store: khal only reads this file.
    home.file.".config/khal/config".source = configFile;
    # khal rewrites its database on every run: make sure the folder exists,
    # but never manage the file itself.
    home.activation.khalDirs =
      lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        $DRY_RUN_CMD mkdir -p $VERBOSE_ARG "$(dirname "${cfg.dbPath}")"
      '';
  };
}
