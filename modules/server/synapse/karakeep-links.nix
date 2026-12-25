# Karakeep links — Matrix links and files saved to Karakeep, tagged by room.
#
# How it works:
#   1. Reads new messages straight from Synapse's database, with its own cursor.
#   2. With nextcloudUrl, bookmarks private links to the saved attachments.
#   3. Tags each bookmark "room: <room name>" (fileInto can pick lists instead).
#   4. Optional, once: tags what the old per-room lists hold (migrateLists).
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/karakeep-links.nix ];
# Settings:    rooms, in the host file; the API key is Karakeep's own
#              (services.karakeep.apiKey, from the vault).
{ config, pkgs, lib, ... }:
let
  cfg = config.services.synapse;
  links = cfg.karakeepLinks;
  useNextcloud = links.nextcloudUrl != null;
  # Its own cursor, apart from message-log's: they read the same table, but
  # one falling behind or being reset should not move the other.
  statePath = "${cfg.dataPath}/karakeep-links";

  python = pkgs.python3.withPackages (ps: [ ps.psycopg2 ps.requests ]);

  # One directory, because a single `writeText` puts one file into the store
  # and the module it imports would resolve to /nix/store. Same shape the RSS
  # and SMS bridges use for matrix_client.
  collectorSrc = pkgs.runCommand "karakeep-links-src" { } ''
    mkdir -p $out
    cp ${import ./karakeep-links-script.nix { inherit pkgs; }} $out/collector.py
    cp ${import ../karakeep/karakeep-client-lib.nix { inherit pkgs; }} $out/karakeep_client.py
    cp ${import ./message-log-script.nix { inherit pkgs; }} $out/message_log.py
    cp ${./nextcloud_media.py} $out/nextcloud_media.py
  '';

  linksConfig = pkgs.writeText "karakeep-links.json" (builtins.toJSON {
    statePath = "${statePath}/state.db";
    karakeepUrl = links.karakeepUrl;
    apiKey = links.apiKey;
    fileInto = links.fileInto;
    tagPrefix = links.tagPrefix;
    listPrefix = links.listPrefix;
    migrateLists = links.migrateLists;
    rooms = links.rooms;
    intervalSeconds = links.intervalSeconds;
    batchSize = links.batchSize;
    httpTimeout = links.httpTimeout;
    nextcloudUrl = links.nextcloudUrl;
    mediaPath = cfg.logMediaPath;
    sources = lib.filterAttrs (name: _: builtins.elem name cfg.logSources) cfg.logSourcePatterns;
    mediaStore = "${cfg.dataPath}/media_store";
    # Which mxc origins are this server's own, and so live under
    # local_content rather than remote_content.
    localServers = [ cfg.serverName ];
    # Read from the database rather than by a bot in the rooms: it sees every
    # room without an invite, and nothing is lost while it is off.
    # The message log publishes this port on loopback.
    database = {
      host = "127.0.0.1";
      port = cfg.logDatabasePort;
      user = cfg.database.user;
      password = cfg.database.password;
      dbname = cfg.database.name;
    };
  });
in
{
  imports = [ ./message-log.nix ../karakeep ];

  options.services.synapse.karakeepLinks = {
    nextcloudUrl = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "https?://[^/@?#[:space:]]+/?");
      default = null;
      example = "https://cloud.example.invalid";
      description = ''
        Save private Nextcloud links to room attachments.

        Set this to the browser address of the local Nextcloud container.
        Its Files must include logMediaPath, and the Synapse user needs
        Docker access to index each file. Null keeps direct Karakeep uploads.
      '';
    };

    karakeepUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:${toString config.services.karakeep.port}";
      defaultText = lib.literalExpression ''"http://127.0.0.1:''${karakeep.port}"'';
      description = "Base URL of the Karakeep instance to file into.";
    };

    apiKey = lib.mkOption {
      type = lib.types.str;
      default = config.services.karakeep.apiKey;
      defaultText = lib.literalExpression "config.services.karakeep.apiKey";
      description = ''
        Karakeep API key: Karakeep's own (services.karakeep.apiKey) by default.

        Karakeep has no endpoint that mints one — it is created in the web UI
        under Settings, API Keys, and pasted into the vault. There is no way
        to declare it from here. Private: set it in the host file from the vault.
      '';
    };

    fileInto = lib.mkOption {
      type = lib.types.enum [ "tag" "list" "both" ];
      default = "tag";
      description = ''
        Where a room's links go: a tag, a list, or both.

        "tag" gives every bookmark the tag `tagPrefix` + the room's name.
        "list" puts it in the list `listPrefix` + the room's name instead,
        which is how this worked before tags. "both" does the two.
      '';
    };

    tagPrefix = lib.mkOption {
      type = lib.types.str;
      default = "room: ";
      description = ''
        Put before the room's name to make its tag.

        A room called "sms: example" gets the tag "room: sms: example", so the
        tags read like the old list names and sort together. Karakeep trims
        the name and drops a leading "#".
      '';
    };

    listPrefix = lib.mkOption {
      type = lib.types.str;
      default = "room: ";
      description = ''
        Put before the room's name to make its list name.

        Used when fileInto is "list" or "both", and by migrateLists to find
        the old per-room lists. A room called "sms: example" gets the list
        "room: sms: example".
      '';
    };

    migrateLists = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Tag the bookmarks in the old per-room lists, once.

        Every list you own named `listPrefix` + X is read (smart lists are
        skipped), and each of its bookmarks gets the tag `tagPrefix` + X. No
        list is changed or deleted; remove them in Karakeep yourself once the
        tags look right.

        It runs when the collector starts, and again each round until it gets
        through once (say, while Karakeep is still starting). After that a
        note in the state file keeps it from running again, unless either
        prefix changes.
      '';
    };

    rooms = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "sms: example" "#news:example.org" "!abcdef:example.org" ];
      description = ''
        Rooms to collect from; empty means every room.

        A room matches if the entry is its name, its canonical alias or its
        room id, so a list can name whichever of the three is stable for that
        room. The name is readable and the one the tag (or list) is named
        after; the id is the one nobody can rename out from under you.

        Matching is exact, not prefix or glob: a room called "sms: example" is
        not selected by "sms:". A name that matches no room is not an error —
        there is no room table to check it against at build time, and a room
        that does not exist yet is a reasonable thing to name.
      '';
    };

    intervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = ''
        How long to wait once caught up. A batch that comes back full is
        followed immediately by the next, so a backlog drains at full speed
        and only an idle reader sleeps.
      '';
    };

    batchSize = lib.mkOption {
      type = lib.types.int;
      default = 200;
      description = "Events to read per query.";
    };

    httpTimeout = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = ''
        Seconds to allow each Karakeep request. Generous because an upload of
        a large attachment goes through the same call.
      '';
    };
  };

  # A warning and no service, rather than an assertion, when the key is
  # missing. Karakeep mints its keys in its own UI, so there is a window
  # between turning this on and having one — and in that window a failed
  # evaluation would block every unrelated rebuild, while a service that
  # started anyway would restart-loop against a 401. Saying so once and
  # staying out of the way is the useful behaviour.
  config = lib.mkMerge [
    (lib.mkIf (links.apiKey == "") {
      warnings = [
        ''
          services.synapse.karakeepLinks is imported but has no
          API key, so nothing is collecting. Create one in Karakeep under
          Settings, API Keys, add it to the vault, set
          services.karakeep.apiKey from it in the host file, and rebuild.
        ''
      ];
    })

    (lib.mkIf (links.apiKey != "") {
    assertions = [
      {
        assertion = useNextcloud -> cfg.logMediaPath != null && cfg.logMediaPath != "";
        message = "Set services.synapse.logMediaPath inside Nextcloud Files to link room attachments.";
      }
      {
        assertion = links.migrateLists -> links.listPrefix != "";
        message = ''
          services.synapse.karakeepLinks.migrateLists needs a
          listPrefix. With an empty one every list in Karakeep would count as
          a room's list, and all of their bookmarks would get tagged.
        '';
      }
    ];

    systemd.tmpfiles.rules = [
      "d ${statePath} 0750 ${cfg.user} users -"
    ];

    systemd.services."matrix-server-synapse-karakeep-links" = {
      description = "Collect Matrix links and attachments into Karakeep";
      wantedBy = [ "multi-user.target" ];
      path = lib.optional useNextcloud pkgs.docker;
      after = [
        "docker-matrix-server-synapse-postgres.service"
        "docker-matrix-server-karakeep.service"
      ] ++ lib.optionals useNextcloud [
        "matrix-server-synapse-message-log.service"
        "docker-matrix-server-nextcloud.service"
      ];

      serviceConfig = {
        User = cfg.user;
        Group = "users";
        ExecStart = "${python}/bin/python3 ${collectorSrc}/collector.py ${linksConfig}";
        # collector.py imports karakeep_client from beside itself.
        Environment = [ "PYTHONPATH=${collectorSrc}" ];
        SyslogIdentifier = "matrix-karakeep-links";
        # Karakeep or Postgres being down is a wait, not a fault: the cursor
        # is ours and the events are not going anywhere.
        Restart = "always";
        RestartSec = "60s";
      };
    };
    })
  ];
}
