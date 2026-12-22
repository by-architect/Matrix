# assistant reminders — tomorrow's events, posted in Matrix the evening before.
#
# How it works:
#   1. Every evening at `time` (21:00) a timer runs a small program once. It
#      reads the next day's events from the calendars in `calendars`, in the
#      agent tools' Nextcloud account (nextcloud.agentTools.account), and
#      posts them as one message in the room `room` ("Reminders"), as the
#      assistant's Matrix user.
#   2. The room is made when the machine starts (a setup unit), with the
#      assistant's allowedSenders invited; the agent tools accept the
#      assistant's invitations as the user (synapse/agent-tools.nix
#      autoJoin), so it is joined before the first reminder, which then
#      notifies like any message. Without them, accept the invite once.
#      Naming one of the assistant's own rooms (services.assistant.rooms)
#      posts there instead.
#   3. A day with nothing on posts nothing. A repeating event is reminded on
#      every day it happens; an event that began on an earlier day is not
#      reminded again.
#   4. A run missed while the machine was off happens when it is back: after
#      midnight it reminds the day that has begun, as "Today". Each day is
#      reminded once.
#   5. `assistant-reminders-test [YYYY-MM-DD]` prints what a day (tomorrow)
#      would post, and posts nothing; `assistant-reminders-test ping` posts a
#      test message in the room now, to see that reminders reach you.
#
# Use it:      import it in a host: imports = [ …/modules/server/assistant/reminders.nix ];
#              (it brings the assistant and Nextcloud's agent tools with it)
# Settings:    calendars, in the host file (without them, the agent tools'
#              default calendar); the passwords are the assistant's Matrix
#              one (services.assistant.password) and the Nextcloud account's
#              (services.nextcloud.agentTools.password).
{ config, pkgs, lib, ... }:
let
  cfg = config.services.assistant.reminders;
  assistant = config.services.assistant;
  synapse = config.services.synapse;
  nextcloud = config.services.nextcloud.agentTools;

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  # One folder: the program, and the Matrix and Nextcloud code it imports
  # from beside itself.
  src = pkgs.runCommand "matrix-assistant-reminders-src" { } ''
    mkdir -p $out
    cp ${./reminders.py} $out/reminders.py
    cp ${import ../synapse/matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
    cp ${../nextcloud/nextcloud_api.py} $out/nextcloud_api.py
  '';

  remindersConfig = pkgs.writeText "matrix-assistant-reminders.json" (builtins.toJSON {
    homeserver = "http://127.0.0.1:${toString synapse.port}";
    inherit (assistant) login;
    password = assistant.password;
    owners = assistant.allowedSenders;
    assistantRooms = "${assistant.statePath}/rooms.json";
    statePath = "${assistant.statePath}/reminders.json";
    inherit (cfg) calendars time room;
    timezone = if config.time.timeZone != null then config.time.timeZone else "UTC";
    nextcloud = {
      inherit (nextcloud) url;
      user = nextcloud.username;
      password = nextcloud.password;
    };
  });

  run = "${python}/bin/python3 ${src}/reminders.py --config ${remindersConfig}";

  remindersTest = pkgs.writeShellScriptBin "assistant-reminders-test" ''
    exec ${run} --test "''${1:-}"
  '';
in
{
  imports = [
    ./.                               # the assistant, whose Matrix user posts
    ../nextcloud/agent-tools.nix      # the Nextcloud account the calendars are read as
  ];

  options.services.assistant.reminders = {
    calendars = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.optional (nextcloud.defaultCalendar != null) nextcloud.defaultCalendar;
      defaultText = lib.literalExpression "[ config.services.nextcloud.agentTools.defaultCalendar ]";
      example = [ "Reminders" "Personal" ];
      description = ''
        Calendars whose events are reminded the evening before, by name.

        Names as Nextcloud shows them, in any case, set in the host file.
        Without them, the agent tools' default calendar, where the assistant
        adds events.
        Their events only: a task list holds no day to be reminded of. A
        name no calendar has is skipped with a warning in the journal.
      '';
    };

    time = lib.mkOption {
      type = lib.types.strMatching "([01][0-9]|2[0-3]):[0-5][0-9]";
      default = "21:00";
      example = "20:30";
      description = ''
        When the next day's events are posted, as HH:MM on the evening before.

        In this machine's time zone (time.timeZone).
      '';
    };

    room = lib.mkOption {
      type = lib.types.str;
      default = "Reminders";
      example = "assistant";
      description = ''
        Name of the room the reminders are posted in.

        Made on the first run, as the assistant's user, with allowedSenders
        invited. One of the assistant's own rooms (services.assistant.rooms)
        is used as it is, so the reminders come where you talk to it.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.calendars != [ ];
        message = ''
          services.assistant.reminders has no calendars to remind. Name them in
          the host file:
            services.assistant.reminders.calendars = [ "Reminders" ];
        '';
      }
    ];

    environment.systemPackages = [ remindersTest ];

    systemd.services."matrix-server-assistant-reminders" = {
      description = "Assistant reminders: tomorrow's events, the evening before";
      after = [
        "docker-matrix-server-synapse.service"
        "docker-matrix-server-nextcloud.service"
        "matrix-server-assistant-user.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      # Synapse or Nextcloud may be starting at the hour (a boot catching the
      # timer up, a rebuild): tried again every 10 minutes, five times at most.
      startLimitIntervalSec = 7200;
      startLimitBurst = 5;
      serviceConfig = {
        Type = "oneshot";
        User = assistant.user;
        Group = "users";
        SyslogIdentifier = "matrix-assistant-reminders";
        WorkingDirectory = assistant.statePath;
        ExecStart = run;
        Restart = "on-failure";
        RestartSec = "10min";
      };
    };

    # The room, made early: the user's account joins it (agent tools'
    # autoJoin) long before the first reminder is posted there.
    systemd.services."matrix-server-assistant-reminders-room" = {
      description = "Assistant reminders: make the room they are posted in";
      wantedBy = [ "multi-user.target" ];
      after = [
        "docker-matrix-server-synapse.service"
        "matrix-server-assistant-user.service"
        "matrix-server-agent-tools.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      startLimitIntervalSec = 3600;
      startLimitBurst = 5;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = assistant.user;
        Group = "users";
        SyslogIdentifier = "matrix-assistant-reminders";
        WorkingDirectory = assistant.statePath;
        ExecStart = "${run} --setup";
        Restart = "on-failure";
        RestartSec = "2min";
      };
    };

    systemd.timers."matrix-server-assistant-reminders" = {
      description = "Assistant reminders: tomorrow's events, the evening before";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* ${cfg.time}:00";
        # A machine that was off at the hour posts once when it is back.
        Persistent = true;
      };
    };
  };
}
