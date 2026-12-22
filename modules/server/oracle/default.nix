# oracle — scheduled AI reports, posted into Matrix rooms.
#
# How it works:
#   1. Each task runs a shell command, asks an AI model about its output,
#      and posts the answer to a Matrix room (made by the bot if missing).
#   2. Each task has its own systemd timer; a run missed while the machine
#      was off happens once when it is back. Run one by hand with
#      systemctl start matrix-server-oracle-<name>.
#
# Use it:      import it in a host: imports = [ …/modules/server/oracle ];
#              (it brings synapse and cliproxyapi with it)
# Settings:    tasks, and password (from the vault), in the host file.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.oracle;
  synapse = config.services.synapse;

  # Only the tasks switched on.
  tasks = builtins.filter (task: task.enable) cfg.tasks;

  statePath = "${synapse.dataPath}/oracle";

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  oracleSrc = pkgs.runCommand "oracle-src" { } ''
    mkdir -p $out
    cp ${import ./oracle-script.nix { inherit pkgs; }} $out/oracle.py
    cp ${import ../synapse/matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
    cp ${import ../synapse/llm-client-lib.nix { inherit pkgs; }} $out/llm_client.py
  '';

  oracleConfig = pkgs.writeText "oracle.json" (builtins.toJSON {
    homeserver = "http://127.0.0.1:${toString synapse.port}";
    login = cfg.login;
    password = cfg.password;
    owner = "@${synapse.admin.username}:${synapse.serverName}";
    statePath = "${statePath}/rooms.json";
    endpoint = cfg.endpoint;
    apiKey = cfg.apiKey;
    model = cfg.model;
    separator = cfg.separator;
    httpTimeout = cfg.httpTimeout;
    maxInputChars = cfg.maxInputChars;
    tasks = map (t: {
      inherit (t) name command prompt room model commandTimeout keep;
      maxInputChars = if t.maxInputChars == null then cfg.maxInputChars else t.maxInputChars;
      title = if t.title != "" then t.title else t.name;
    }) tasks;
  });
in
{
  imports = [ ../synapse ../cliproxyapi ../common.nix ];   # the shared AppData/server folder
  options.services.oracle = {
    user = lib.mkOption {
      type = lib.types.str;
      description = "The user the oracle runs as, who also owns its folders: the machine's main user.";
    };

    login = lib.mkOption {
      type = lib.types.str;
      default = "oracle";
      description = ''
        Matrix user name the bot posts as (the part before the colon).

        Created on first start, with `password`.
      '';
    };

    password = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password of the bot's Matrix account (`login`).

        Private: set it in the host file from the vault.
      '';
    };

    endpoint = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:${toString config.services.cliproxyapi.settings.server.port}/v1/chat/completions";
      defaultText = lib.literalExpression ''"http://127.0.0.1:''${cliproxyapi port}/v1/chat/completions"'';
      description = ''
        Full URL of the OpenAI-style chat API that writes the reports.

        Defaults to this host's CLIProxyAPI (the Claude subscription). When
        its limit is reached, a task waits for the reset and then reports:
        its unit stays running meanwhile (a oneshot has no start timeout).
      '';
    };

    apiKey = lib.mkOption {
      type = lib.types.str;
      default = config.services.cliproxyapi.apiKey;
      defaultText = lib.literalExpression "config.services.cliproxyapi.apiKey";
      description = ''
        API key sent to `endpoint`.

        Defaults to the key CLIProxyAPI's clients send
        (services.cliproxyapi.apiKey, set in the host file from the vault).
      '';
    };

    model = lib.mkOption {
      type = lib.types.str;
      default = "claude-haiku-5-5";
      example = "claude-sonnet-5-5";
      description = ''
        Model for tasks that name none.

        One CLIProxyAPI lists (GET /v1/models); "<model>(high)" runs it at
        that thinking effort.
      '';
    };

    separator = lib.mkOption {
      type = lib.types.str;
      default = "────────────────────";
      description = "Written between a report's title and its body.";
    };

    httpTimeout = lib.mkOption {
      type = lib.types.int;
      default = 3600;
      description = ''
        Seconds to wait for a model to answer.

        An hour, because nobody is waiting and a short timeout only loses
        the work. Not the wait for a used-up limit, which comes between
        requests and has no end.
      '';
    };

    maxInputChars = lib.mkOption {
      type = lib.types.int;
      default = 60000;
      description = ''
        Most characters of a command's output passed to the model.

        Each task's `keep` says which end survives. About four characters make
        a token, so this must fit the model's context window with room for the
        prompt and the answer: Claude's is large (200,000 tokens and more),
        but a model given too much still answers from only part of it. A line
        is logged when output is cut.
      '';
    };

    tasks = lib.mkOption {
      default = [ ];
      description = "Reports to make, each on its own schedule.";
      example = lib.literalExpression ''
        [
          {
            name = "chats";
            title = "Who you talked to";
            command = "cat /home/me/chats.json";
            room = "oracle: reports";
            interval = "1M";
            prompt = "Summarise who I spoke with most, and about what.";
          }
          {
            name = "lesson";
            title = "Tomorrow";
            command = "cat /home/me/plan.md";
            room = "oracle: plans";
            onCalendar = "*-*-* 21:00:00";
            prompt = "Say which lesson is tomorrow, in one line.";
          }
        ]
      '';
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.strMatching "[a-zA-Z0-9-]+";
            description = ''
              Short name, unique across tasks.

              It names the unit (matrix-server-oracle-<name>), which you start
              to run a report by hand.
            '';
          };

          enable = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = "Run this task. False keeps it written down but off.";
          };

          title = lib.mkOption {
            type = lib.types.str;
            default = "";
            description = ''
              Heading put above the answer. Empty uses the task's name.
            '';
          };

          command = lib.mkOption {
            type = lib.types.str;
            description = ''
              Shell command whose output the model is shown.

              Runs as this host's user. If it fails, the task fails; nothing
              is posted to the room.
            '';
          };

          packages = lib.mkOption {
            type = lib.types.listOf lib.types.package;
            default = [ ];
            example = lib.literalExpression "[ pkgs.khal ]";
            description = ''
              Extra packages on this task's PATH.

              Per task, so a calendar reader is not added to a task that only
              reads a log.
            '';
          };

          commandTimeout = lib.mkOption {
            type = lib.types.int;
            default = 120;
            description = "Seconds the collecting command may take.";
          };

          prompt = lib.mkOption {
            type = lib.types.str;
            description = ''
              What to ask about the output.

              The model sees only this and the command's output: no history,
              and no memory of earlier runs.
            '';
          };

          room = lib.mkOption {
            type = lib.types.str;
            description = ''
              Name of the room to report into.

              Made on first run if it does not exist. Several tasks can share
              one.
            '';
          };

          model = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Model for this task, or null for the default.";
          };

          maxInputChars = lib.mkOption {
            type = lib.types.nullOr lib.types.int;
            default = null;
            description = ''
              Output limit for this task; null uses the top-level one.

              Worth setting per task: a day of calendar entries is a few
              hundred characters, a month of group chat eighty thousand.
            '';
          };

          keep = lib.mkOption {
            type = lib.types.enum [ "head" "tail" ];
            default = "tail";
            description = ''
              Which end of long output to keep: "head" or "tail".

              Applies when the output is longer than maxInputChars. "tail"
              suits output in time order, where the recent end matters. "head"
              suits output already sorted by importance, like errors by count.
            '';
          };

          interval = lib.mkOption {
            type = lib.types.str;
            default = "";
            description = ''
              How often to run, as a systemd time span: "1d", "1M", "12h".
              Measured from the end of the last run.

              Set this or onCalendar, not both.
            '';
          };

          onCalendar = lib.mkOption {
            type = lib.types.str;
            default = "";
            description = ''
              When to run, as a systemd calendar time.

              "*-*-* 07:00:00" is every morning, "Mon *-*-* 18:00:00" Monday
              evenings. Better than interval for reports about a set time,
              such as tomorrow's lesson the evening before.
            '';
          };
        };
      });
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.password != "";
        message = ''
          services.oracle is imported but services.oracle.password
          is empty. It logs in as an ordinary user and cannot create its own
          account.
        '';
      }
      {
        assertion = cfg.apiKey != "";
        message = ''
          services.oracle asks CLIProxyAPI, which refuses a request without its
          key, so no report would ever be written. Set it in the host file
          from the vault:

            services.cliproxyapi.apiKey = vault."matrix-key-cliproxyapi".password;
        '';
      }
    ] ++ map (t: {
      assertion = (t.interval != "") != (t.onCalendar != "");
      message = ''
        oracle task "${t.name}" must set exactly one of interval and
        onCalendar. With neither it would never run; with both, systemd would
        fire it on whichever came first, which is not a schedule anyone meant.
      '';
    }) tasks;

    systemd.tmpfiles.rules = [
      "d ${statePath} 0750 ${cfg.user} users -"
    ];

    systemd.services = {
      # It logs in; it cannot create its own account.
      "matrix-server-oracle-user" = {
        description = "Create the oracle Matrix account";
        wantedBy = [ "multi-user.target" ];
        after = [ "docker-matrix-server-synapse.service" ];
        requires = [ "docker-matrix-server-synapse.service" ];
        path = with pkgs; [ docker coreutils ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = ''
          for _ in $(seq 1 60); do
            docker exec matrix-server-synapse \
              curl -sf http://localhost:8008/_matrix/client/versions >/dev/null 2>&1 && break
            sleep 5
          done

          docker exec matrix-server-synapse register_new_matrix_user \
            -c /config/homeserver.yaml \
            -u ${lib.escapeShellArg cfg.login} \
            -p ${lib.escapeShellArg cfg.password} \
            --no-admin http://localhost:8008 2>&1 | grep -v "User ID already taken" || true
        '';
      };
    } // lib.listToAttrs (map
      (t: lib.nameValuePair "matrix-server-oracle-${t.name}" {
        description = "Oracle report: ${t.name}";
        after = [ "docker-matrix-server-synapse.service" "cliproxyapi.service" ];
        # What a collecting command can reach for without naming a store
        # path. Not an attempt to anticipate everything -- a task needing
        # more can call an absolute path, or a script of its own -- but
        # these are what reading a log or a JSON file actually takes.
        path = (with pkgs; [ bash coreutils systemd gnused gnugrep gawk jq curl ])
          ++ t.packages;

        serviceConfig = {
          Type = "oneshot";
          User = cfg.user;
          Group = "users";
          WorkingDirectory = statePath;
          ExecStart =
            "${python}/bin/python3 ${oracleSrc}/oracle.py"
            + " --config ${oracleConfig} --task ${t.name}";
        };
      })
      tasks);

    systemd.timers = lib.listToAttrs (map
      (t: lib.nameValuePair "matrix-server-oracle-${t.name}" {
        description = "Oracle report: ${t.name}";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          # Persistent so a machine that was off over a scheduled run catches
          # up once when it comes back, rather than skipping the report or
          # firing every missed one at once.
          Persistent = true;
        } // lib.optionalAttrs (t.interval != "") {
          # Let the containers settle after a reboot before the first run.
          OnBootSec = "5min";
          OnUnitActiveSec = t.interval;
        } // lib.optionalAttrs (t.onCalendar != "") {
          OnCalendar = t.onCalendar;
        };
      })
      tasks);

  };
}
