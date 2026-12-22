# message-log — writes every chat message Synapse stores to a JSON log.
#
# How it works:
#   1. A small program reads new messages straight from Synapse's Postgres
#      tables, opened on 127.0.0.1 only while this is on. (Internal tables:
#      a Synapse upgrade could change them.)
#   2. It keeps the rooms of the bridges named in `logSources` and adds one
#      JSON record per message to `logPath`, which `matrix log` can read.
#   3. With `logMediaPath` set, attachments are copied out of Synapse's
#      media folder too.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/message-log.nix ];
{ config, pkgs, lib, ... }:
let
  cfg = config.services.synapse;
  # A bridge's settings when the host imports it; { } when not, and the
  # patterns below then use that bridge's own defaults.
  bridge = name: (cfg.bridges or { }).${name} or { };
  esc = lib.escapeRegex;
  statePath = "${cfg.dataPath}/message-log";

  python = pkgs.python3.withPackages (ps: [ ps.psycopg2 ]);

  logConfig = pkgs.writeText "synapse-message-log.json" (builtins.toJSON {
    statePath = "${statePath}/state.db";
    logPath = cfg.logPath;
    intervalSeconds = cfg.logIntervalSeconds;
    mediaPath = cfg.logMediaPath;
    mediaStore = "${cfg.dataPath}/media_store";
    # Which mxc origins are this server's own, and so live under
    # local_content rather than remote_content.
    localServers = [ cfg.serverName ];
    batchSize = cfg.logBatchSize;
    includeBodies = cfg.logBodies;
    host = config.networking.hostName;
    database = {
      host = "127.0.0.1";
      port = cfg.logDatabasePort;
      user = cfg.database.user;
      password = cfg.database.password;
      dbname = cfg.database.name;
    };
    # name -> regex matching the users that make a room belong to that source
    sources = lib.filterAttrs (n: _: builtins.elem n cfg.logSources) cfg.logSourcePatterns;
  });
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse = {
    logPath = lib.mkOption {
      type = lib.types.str;
      example = "/home/alice/.local/share/matrix/server-chat.json";
      description = ''
        JSON-lines file the messages are added to: alongside the other matrix
        logs, ~/.local/share/matrix/<host>-chat.json of `user`.

        Same record shape as the other logs, so `matrix log` and log-reporter
        read it like any other.
      '';
    };

    logSources = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "whatsapp" "signal" "mail" "sms" ];
      description = ''
        Which conversations to log, by the bridge that owns them.

        Empty logs nothing, and there is no "all": name each one, so turning
        on a bridge never starts recording it by surprise. A room belongs to
        a source once a user matching its pattern (logSourcePatterns) has
        posted in it, so your own replies in that room are logged too.
      '';
    };

    logSourcePatterns = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        whatsapp = "^@whatsapp(bot|_)";
        signal = "^@signal(bot|_)";
        gmessages = "^@gmessages(bot|_)";
        linkedin = "^@linkedin(bot|_)";
        mail = "^@${(bridge "postmoogle").login or "postmoogle"}:";
        # The SMS bridge speaks as a user per number (sms_<number>).
        sms = "^@${esc (bridge "sms").userPrefix or "sms_"}";
        rss = "^@${(bridge "rss").login or "rssbot"}:";
        logs = "^@${(bridge "logs").login or "logbot"}:";
      };
      defaultText = lib.literalExpression "the localparts each bridge posts under";
      description = ''
        Regular expression per source, matched against user IDs.

        The mautrix bridges post as a bot and one user per contact
        (`@whatsappbot:`, `@whatsapp_<id>:`), so one pattern covers both,
        as does the SMS bridge's prefix. The other bridges written here post
        as one account, named by that bridge's `login` option.
      '';
    };

    logMediaPath = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/home/you/Storage/Chats/media";
      description = ''
        Folder to copy attachments into.

        Files go to `<bridge>/<room>/<date>_<event>_<filename>`, and the
        record's `path` field points at the copy. They are copied from
        Synapse's own media folder, not downloaded. Null copies nothing but
        still records the `mxc://` URL, name, type and size. Encrypted
        attachments are never copied: their key exists only on the clients.
      '';
    };

    logBodies = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Include the message text.

        Off keeps only who, where, when, type and length. Note the log is a
        second plain-text copy of every conversation. Encrypted rooms give
        only this metadata either way: Synapse never sees their text.
      '';
    };

    logIntervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds between passes over the events table.";
    };

    logBatchSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 500;
      description = ''
        Events read per pass.

        Limits how much of the first backlog is written at once.
      '';
    };

    logDatabasePort = lib.mkOption {
      type = lib.types.port;
      default = 5433;
      description = ''
        Host port for Synapse's Postgres, on 127.0.0.1 only.

        Opened only while `logEnabled` is on; otherwise the database is
        reachable only from the Docker network. 5433, not 5432, so it cannot
        clash with a Postgres running on the host.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.logSources != [ ];
        message = ''
          synapse's message log is imported but logSources is empty, so nothing would
          be recorded. Name the bridges to log, for example:

            logSources = [ "whatsapp" "signal" "mail" "sms" ];
        '';
      }
      {
        assertion = lib.all (s: cfg.logSourcePatterns ? ${s}) cfg.logSources;
        message = ''
          synapse.logSources names ${
            lib.concatStringsSep ", "
              (lib.filter (s: !(cfg.logSourcePatterns ? ${s})) cfg.logSources)
          }, which has no pattern in logSourcePatterns. Add one there, or
          correct the name — known sources are ${
            lib.concatStringsSep ", " (lib.attrNames cfg.logSourcePatterns)
          }.
        '';
      }
    ];

    # Only while logging is on, and only on loopback.
    virtualisation.oci-containers.containers."matrix-server-synapse-postgres".ports =
      [ "127.0.0.1:${toString cfg.logDatabasePort}:5432" ];

    systemd.tmpfiles.rules = [
      "d ${statePath} 0750 ${cfg.user} users -"
      "d ${builtins.dirOf cfg.logPath} 0755 ${cfg.user} users -"
    ] ++ lib.optional (cfg.logMediaPath != null)
      "d ${cfg.logMediaPath} 0750 ${cfg.user} users -";

    systemd.services."matrix-server-synapse-message-log" = {
      description = "Write Synapse's messages to a JSON log";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker-matrix-server-synapse-postgres.service" ];

      serviceConfig = {
        User = cfg.user;
        Group = "users";
        ExecStart = "${python}/bin/python3 ${
          import ./message-log-script.nix { inherit pkgs; }
        } --config ${logConfig}";
        Restart = "always";
        RestartSec = "60s";
      };
    };
  };
}
