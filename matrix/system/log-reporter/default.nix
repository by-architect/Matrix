# log-reporter — sends chosen lines from this host's JSON logs to Matrix rooms.
#
# How it works:
#   1. Every service here logs one JSON record per line, with the same fields.
#   2. Every intervalSeconds (30) it reads the new lines of each file in
#      `sources` and keeps those whose fields match that source's filter.
#   3. It posts them to the server's log endpoint (synapse.bridges.logs),
#      which puts them in the room "Log: <name>". So a host needs only the
#      endpoint's token, not a Matrix account.
#
# Use it:      import it in a host: imports = [ …/matrix/system/log-reporter ];
# Settings:    sources, in the host file; token, in the host file from
#              the vault
{ config, pkgs, lib, ... }:
let
  # This machine's data (its user), from its vault note matrix-host-<name> (../../helpers/host-data.nix).
  hostConfig = (import ../../helpers/host-data.nix { }).${config.networking.hostName};

  cfg = config.services.log-reporter;

  sourceType = lib.types.submodule {
    options = {
      name = lib.mkOption {
        type = lib.types.str;
        example = "sync-backup-manager-failures";
        description = ''
          Room to post to: the lines go to the room `Log: <name>`.

          Several sources may share one name to land in the same room.
        '';
      };

      path = lib.mkOption {
        type = lib.types.str;
        example = "/home/you/.local/share/matrix/mjolnir-sync_backup_logs.json";
        description = ''
          Log file to follow, one JSON record per line.

          A file that does not exist yet is not an error; it is picked up when
          it appears.
        '';
      };

      match = lib.mkOption {
        type = lib.types.attrsOf (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
        default = { };
        example = { status = [ "fail" "warn" ]; service = "sync-backup-manager"; };
        description = ''
          Field values a record needs to be sent.

          Every field listed must match; for one field, any of its values will
          do: "status is fail or warn, and service is sync-backup-manager".
          An empty set sends everything.
        '';
      };

      exclude = lib.mkOption {
        type = lib.types.attrsOf (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
        default = { };
        example = { name = [ "logos-sd-backup-to-mjolnir" ]; };
        description = ''
          Field values that drop a record even when `match` took it.

          For the one noisy job that would otherwise drown the room.
        '';
      };

      template = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "{name}: {status} — {data}";
        description = ''
          Message text, with `{field}` replaced from the record.

          A null or missing field becomes empty, not an error. Null uses
          `defaultTemplate`.
        '';
      };

      style = lib.mkOption {
        type = lib.types.nullOr (lib.types.enum [ "ssh" "power" ]);
        default = null;
        example = "ssh";
        description = ''
          A built-in one-line message instead of `template`, `fields` and `level`.

          "ssh" sends only SSH logins, as `ssh 12:29 -> <host> <ip>:<port>`
          with a success or fail icon. "power" sends each start, wake,
          shutdown and crash, as `<host> 10:47 07-11-2026 boot` with a
          power-up or power-down icon. Other records of the file are dropped.
        '';
      };

      fields = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "name" "source" "target" "log" ];
        description = ''
          Record fields to show below the message, in colour.

          Field names are dim and values highlighted. Empty sends the message
          alone.
        '';
      };

      level = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "error";
        description = ''
          One fixed level for every record of this source.

          The level sets the message's icon and colour. Overrides `levelField`.
        '';
      };

      levelField = lib.mkOption {
        type = lib.types.str;
        default = "status";
        description = ''
          Record field that sets the level, through `levelMap`.

          The default, "status", holds fail/warn/success.
        '';
      };

      levelMap = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {
          fail = "error";
          failed = "error";
          error = "error";
          warn = "warning";
          warning = "warning";
          success = "success";
          started = "debug";
        };
        description = ''
          Which level each field value stands for.

          Anything not listed becomes `info`.
        '';
      };
    };
  };
in
{
  options.services.log-reporter = {
    endpoint = lib.mkOption {
      type = lib.types.str;
      default = "http://mjolnir:8010";
      example = "http://mjolnir.tail1234.ts.net:8010";
      description = ''
        Address of the server's log endpoint (synapse.bridges.logs).

        Plain HTTP is fine over the tailnet, which is already encrypted.
      '';
    };

    token = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        The token the log endpoint checks; without it every line is rejected.

        Private: set it in the host file from the vault.
      '';
    };

    sources = lib.mkOption {
      type = lib.types.listOf sourceType;
      default = [ ];
      description = ''
        Log files to send to Matrix rooms. Paths are written in full.

        This runs on the host that writes the logs, not on the server: the
        synced copies arrive late, and a failure is worth knowing sooner.
      '';
    };

    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = ''
        Seconds between two reads of the log files.

        It polls instead of watching the files: they grow all the time, so a
        watch would fire nonstop and gain nothing.
      '';
    };

    defaultTemplate = lib.mkOption {
      type = lib.types.str;
      default = "[{service}] {command} {name}: {status}{data}";
      description = "Message text for sources that set no `template`.";
    };

    dedupeSeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 300;
      description = ''
        Collapse identical messages seen within this many seconds.

        A job failing every ten seconds would otherwise fill the room. The
        next message that gets through says `(×N since last report)`. Zero
        sends every matching line.
      '';
    };

    notifyOn = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "error" "critical" "warning" ];
      example = [ "error" ];
      description = ''
        Levels that notify you. Everything else lands in the room silently.

        Silent lines are sent as `m.notice`, which Matrix's default push rules
        never notify for. Set to `[ ]` for a room that never notifies.
      '';
    };

    timeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds to wait on the endpoint before giving up a line.";
    };

    statePath = lib.mkOption {
      type = lib.types.str;
      default = "/home/${hostConfig.user.name}/.local/state/matrix/log-reporter.db";
      defaultText = lib.literalExpression "under the user's state directory";
      description = ''
        Where the read position in each file is remembered.

        After a restart it goes on from there instead of replaying megabytes
        of old lines. Delete it to start again from the current end.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.sources != [ ];
        message = ''
          services.log-reporter is enabled but `sources` is empty,
          so it would follow nothing. Add at least one source, or turn it off.
        '';
      }
      {
        assertion = cfg.token != "";
        message = ''
          log-reporter needs services.log-reporter.token (set it in the host
          file from the vault) — the same token the log endpoint checks.
          Without it every line is rejected with 401.
        '';
      }
    ];

    systemd.tmpfiles.rules = [
      "d ${builtins.dirOf cfg.statePath} 0750 ${hostConfig.user.name} users -"
    ];

    systemd.services.matrix-log-reporter = {
      description = "log-reporter: ship filtered log lines into Matrix";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      serviceConfig = {
        # As the user who owns the logs: some of these files are written by
        # services running as other users but are world-readable, and running
        # as root to read them would be more privilege than following a log
        # needs.
        User = hostConfig.user.name;
        Group = "users";
        ExecStart = "${pkgs.python3}/bin/python3 ${import ./log-reporter-script.nix { inherit pkgs; }} --config ${
          pkgs.writeText "log-reporter.json" (builtins.toJSON {
            statePath = cfg.statePath;
            endpoint = cfg.endpoint;
            token = cfg.token;
            intervalSeconds = cfg.intervalSeconds;
            defaultTemplate = cfg.defaultTemplate;
            dedupeSeconds = cfg.dedupeSeconds;
            notifyOn = cfg.notifyOn;
            timeout = cfg.timeout;
            sources = map (s: {
              inherit (s) name path match exclude levelField levelMap fields style;
              template = s.template;
              level = s.level;
            }) cfg.sources;
          })
        }";
        Restart = "always";
        RestartSec = "60s";
      };
    };
  };
}
