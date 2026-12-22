# rss — the RSS bridge: RSS and Atom feeds as Matrix rooms, one per feed.
#
# How it works:
#   1. A small program logs in as a normal Matrix user (rssbot, made on first
#      start) and makes a room "Rss: <name>" for each feed.
#   2. Every 15 minutes it reads every feed and posts the new items, with a
#      short text and a picture (uploaded to Synapse).
#   3. It only posts: nothing said in a feed room goes anywhere.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/rss.nix ];
# Settings:    feeds, in the host file;
#              the bot's password is `password`, from the vault in the host file.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.synapse.bridges.rss;
  statePath = "${config.services.synapse.dataPath}/rss";
  serverName = config.services.synapse.serverName;

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ps.feedparser ]);

  # One directory, because a single `writeText` puts one file
  # into the store and the modules it imports would resolve to /nix/store.
  bridgeSrc = pkgs.runCommand "rss-bridge-src" { } ''
    mkdir -p $out
    cp ${import ./rss-bridge-script.nix { inherit pkgs; }} $out/bridge.py
    cp ${import ./matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
  '';

  bridgeConfig = pkgs.writeText "rss-bridge.json" (builtins.toJSON {
    statePath = "${statePath}/state.db";
    homeserver = "http://127.0.0.1:${toString config.services.synapse.port}";
    login = cfg.login;
    password = cfg.password;
    feeds = cfg.feeds;
    owners = map (u: "@${u}:${serverName}") cfg.owners;
    intervalSeconds = cfg.intervalSeconds;
    fetchTimeout = cfg.fetchTimeout;
    initialItems = cfg.initialItems;
    summaryChars = cfg.summaryChars;
    maxImageBytes = cfg.maxImageBytes;
    userAgent = cfg.userAgent;
  });
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.rss = {
    isAppservice = lib.mkOption {
      type = lib.types.bool;
      default = false;
      internal = true;
      readOnly = true;
      description = ''
        Always false: this bridge is not an appservice.

        It writes no registration.yaml, and Synapse will not start if it is
        pointed at a missing file.
      '';
    };

    login = lib.mkOption {
      type = lib.types.str;
      default = "rssbot";
      description = ''
        Matrix user name the bridge logs in as.

        Made on first start with `password`.
      '';
    };

    password = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password of the bridge's Matrix user (`login`).

        The build stops while it is empty. Private: set it in the host file
        from the vault.
      '';
    };

    feeds = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = lib.literalExpression ''
        { nixos = "https://nixos.org/blog/announcements-rss.xml"; }
      '';
      description = ''
        Feeds to post, as name = URL.

        The name becomes the room title, `Rss: <name>`. Set in the host
        file. Renaming a feed
        makes a new room; the old room is left alone.
      '';
    };

    owners = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ config.services.synapse.admin.username ];
      defaultText = lib.literalExpression "[ the admin user ]";
      description = ''
        Matrix users invited to each feed room, as admins.

        User names without @ or :server. The bridge makes the room and would
        otherwise be its only admin.
      '';
    };

    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 900;
      description = "Seconds between passes over every feed.";
    };

    fetchTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = ''
        Seconds to wait for one feed.

        A feed that hangs is logged and tried again next pass.
      '';
    };

    initialItems = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 3;
      description = ''
        How many existing items to post when a feed is first seen.

        The rest are marked as done. Zero posts nothing until something new
        appears.
      '';
    };

    summaryChars = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 400;
      description = ''
        How much of each item's text to post, in characters.

        Cut at a word boundary. Zero posts the title and link only.
      '';
    };

    maxImageBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5242880; # 5 MiB
      description = ''
        Largest image to attach to an item, in bytes.

        Images are uploaded to Synapse (clients do not show images from other
        sites), so each one takes space here. A bigger image is skipped; the
        item still posts.
      '';
    };

    userAgent = lib.mkOption {
      type = lib.types.str;
      default = "matrix-rss-bridge";
      description = ''
        User-Agent to send.

        Some feeds refuse the default Python one.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.feeds != { };
        message = ''
          synapse.bridges.rss is imported but `feeds` is empty, so there is
          nothing to poll. Name feeds in the host file, for example:

            bridges.rss.feeds = { nixos = "https://nixos.org/blog/announcements-rss.xml"; };
        '';
      }
      {
        assertion = cfg.password != "";
        message = ''
          synapse.bridges.rss is imported but its password
          (bridges.rss.password) is empty. The bridge logs in as a normal
          Matrix account and cannot start without one.
        '';
      }
    ];

    systemd.tmpfiles.rules = [
      "d ${statePath} 0750 ${config.services.synapse.user} users -"
    ];

    systemd.services."matrix-server-synapse-rss" = {
      description = "RSS to Matrix bridge";
      wantedBy = [ "multi-user.target" ];
      after = [
        "docker-matrix-server-synapse.service"
        "matrix-server-synapse-rss-user.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];

      serviceConfig = {
        User = config.services.synapse.user;
        Group = "users";
        ExecStart = "${python}/bin/python3 ${bridgeSrc}/bridge.py --config ${bridgeConfig}";
        Restart = "always";
        # Long enough that a persistent fault cannot hammer Synapse's login
        # rate limiter into locking the account out.
        RestartSec = "120s";
      };
    };

    # The bridge logs in; it cannot create its own account.
    systemd.services."matrix-server-synapse-rss-user" = {
      description = "Create the RSS bridge Matrix account";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker-matrix-server-synapse.service" ];
      requires = [ "docker-matrix-server-synapse.service" ];
      before = [ "matrix-server-synapse-rss.service" ];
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
  };
}
