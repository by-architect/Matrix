# karakeep rss — files new RSS feed entries into Karakeep, tagged by feed.
#
# How it works:
#   1. A Python poller (rss-script.nix) reads every feed each `intervalSeconds`.
#   2. Each new entry becomes a bookmark tagged "rss: <feed>", and also
#      "rss: <group>" for the group it sits in in feedGroups ("rss: technology").
#      fileInto can put them in a list per feed instead, as this used to.
#      Karakeep's own feed support is not used: it cannot tag by feed.
#   3. Optional, once: tags what the old per-feed lists hold (migrateLists).
#   4. What was filed is remembered in a small database in `dataPath`/rss.
#
# Use it:      import it in a host: imports = [ …/modules/server/karakeep/rss.nix ];
# Settings:    feedGroups and lists, in the host file; the API key is
#              services.karakeep.apiKey, set there from the vault (Karakeep:
#              Settings, API Keys).
{ config, pkgs, lib, ... }:
let
  karakeep = config.services.karakeep;
  cfg = karakeep.rss;
  # The feed groups: { "<group>" = { "<feed>" = "<url>"; }; }.
  feedLists = cfg.feedGroups;
  statePath = "${karakeep.dataPath}/rss";

  # Feeds asking this machine's RSSHub over https. It only speaks plain
  # http, so such a feed never reads, nothing is filed, and its tag never
  # appears (a tag is made with the first bookmark that gets it).
  # Our RSSHub when the host imports it (NixOS has a services.rsshub of its own,
  # so look for one of ours: image).
  rsshub = config.services.rsshub;
  httpsRsshubFeeds = lib.optionals (rsshub ? image) (lib.attrNames (lib.filterAttrs
    (_: url: lib.hasPrefix "https://" url && lib.hasInfix ":${toString rsshub.port}/" url)
    cfg.feeds));

  # Feed name -> the groups in feedGroups it was taken from, for the group
  # tags. A feed set directly in `feeds` belongs to none.
  feedGroups = lib.foldl'
    (all: group: all // lib.mapAttrs
      (feed: _: (all.${feed} or [ ]) ++ [ group ])
      (feedLists.${group} or { }))
    { }
    cfg.lists;

  python = pkgs.python3.withPackages (ps: [ ps.feedparser ps.requests ]);

  # One directory, because a single `writeText` puts one file into the store
  # and the module it imports would resolve to /nix/store.
  pollerSrc = pkgs.runCommand "karakeep-rss-src" { } ''
    mkdir -p $out
    cp ${import ./rss-script.nix { inherit pkgs; }} $out/poller.py
    cp ${import ./karakeep-client-lib.nix { inherit pkgs; }} $out/karakeep_client.py
  '';

  pollerConfig = pkgs.writeText "karakeep-rss.json" (builtins.toJSON {
    statePath = "${statePath}/state.db";
    karakeepUrl = cfg.karakeepUrl;
    apiKey = cfg.apiKey;
    feeds = cfg.feeds;
    groups = if cfg.groupTags then lib.filterAttrs (feed: _: cfg.feeds ? ${feed}) feedGroups else { };
    fileInto = cfg.fileInto;
    tagPrefix = cfg.tagPrefix;
    listPrefix = cfg.listPrefix;
    migrateLists = cfg.migrateLists;
    intervalSeconds = cfg.intervalSeconds;
    initialItems = cfg.initialItems;
    httpTimeout = cfg.httpTimeout;
  });
in
{
  imports = [ ./. ];   # Karakeep itself

  options.services.karakeep.rss = {
    feedGroups = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.str);
      default = { };
      example = lib.literalExpression ''{ technology.nixos = "https://nixos.org/blog/announcements-rss.xml"; }'';
      description = ''
        Feed groups, by name: each a set of feed name to URL.

        `lists` picks the groups to follow. A feed of RSSHub on this machine
        is http://127.0.0.1:<port>/<route> (it has no https).
      '';
    };

    lists = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "news" "technology" ];
      description = ''
        Feed groups from feedGroups to follow, by name.

        Every feed in each named group is followed. Fills `feeds`; with
        groupTags on, each entry is also tagged with its group's name.
      '';
    };

    feeds = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = lib.foldl' (all: name: all // (feedLists.${name} or { })) { } cfg.lists;
      defaultText = lib.literalExpression "the feeds of every list named in `lists`";
      example = lib.literalExpression ''{ nixos = "https://nixos.org/blog/announcements-rss.xml"; }'';
      description = ''
        Feeds to follow, as name to URL.

        Filled from `lists` by default. The name becomes the tag
        (`rss: <name>`) and the key its state is kept under. Renaming a feed
        makes a new tag; bookmarks with the old one keep it.
      '';
    };

    karakeepUrl = lib.mkOption {
      type = lib.types.str;
      default = "http://127.0.0.1:${toString karakeep.port}";
      defaultText = lib.literalExpression ''"http://127.0.0.1:''${karakeep.port}"'';
      description = "Base URL of the Karakeep instance to file into.";
    };

    apiKey = lib.mkOption {
      type = lib.types.str;
      default = karakeep.apiKey;
      defaultText = lib.literalExpression "config.services.karakeep.apiKey";
      description = ''
        Karakeep API key: services.karakeep.apiKey unless set.

        The Matrix link collector uses the same key. Karakeep cannot make one
        over its API: create it in the web UI under Settings, API Keys, and
        paste it into the vault.
      '';
    };

    fileInto = lib.mkOption {
      type = lib.types.enum [ "tag" "list" "both" ];
      default = "tag";
      description = ''
        Where a feed's entries go: tags, a list, or both.

        "tag" gives every bookmark the tag `tagPrefix` + the feed's name (and
        its group's, see groupTags). "list" puts it in the list `listPrefix` +
        the feed's name instead, which is how this worked before tags. "both"
        does the two.
      '';
    };

    tagPrefix = lib.mkOption {
      type = lib.types.str;
      default = "rss: ";
      description = ''
        Text put before a feed's (or group's) name to make its tag.

        A feed called "Hacker News" in the group "news" gives the tags
        "rss: Hacker News" and "rss: news", which sort together in Karakeep.
      '';
    };

    groupTags = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Also tag each entry with the group its feed is in.

        The groups are the names in feedGroups
        ("technology", "fun", …), so one tag gathers every feed of a kind.
      '';
    };

    listPrefix = lib.mkOption {
      type = lib.types.str;
      default = "rss: ";
      description = ''
        Text put before a feed's name to make its list name.

        Used when fileInto is "list" or "both", and by migrateLists to find
        the old per-feed lists. A feed called "Hacker News" becomes the list
        "rss: Hacker News".
      '';
    };

    migrateLists = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Tag the bookmarks in the old per-feed lists, once.

        Every list you own named `listPrefix` + X is read (smart lists are
        skipped), and each of its bookmarks gets the tag `tagPrefix` + X, plus
        X's group tag. No list is changed or deleted; remove them in Karakeep
        yourself once the tags look right.

        It runs when the poller starts, and again each round until it gets
        through once (say, while Karakeep is still starting). After that a
        note in the state file keeps it from running again, unless either
        prefix changes.
      '';
    };

    intervalSeconds = lib.mkOption {
      type = lib.types.int;
      default = 900;
      description = ''
        Seconds to wait between passes over every feed.

        Fifteen minutes is already faster than most feeds publish.
      '';
    };

    initialItems = lib.mkOption {
      type = lib.types.int;
      default = 10;
      description = ''
        Newest entries to take from a feed the first time it is seen.

        Without a limit a new feed would dump its whole history into the
        list. After that, every new entry is taken.
      '';
    };

    httpTimeout = lib.mkOption {
      type = lib.types.int;
      default = 60;
      description = "Seconds to allow each Karakeep request.";
    };
  };

  # A warning and no service when the key is missing, rather than an
  # assertion: Karakeep mints keys only in its own UI, so there is a window
  # between turning this on and having one, and a failed evaluation in that
  # window would block every unrelated rebuild.
  config = lib.mkMerge [
    (lib.mkIf (cfg.apiKey == "") {
      warnings = [
        ''
          services.karakeep.rss is imported but has no API key,
          so no feeds are being polled. Create one in Karakeep under Settings,
          API Keys, put it in the vault, set services.karakeep.apiKey from it
          in the host file and rebuild.
        ''
      ];
    })

    (lib.mkIf (cfg.apiKey != "") {
      warnings = lib.optional (httpsRsshubFeeds != [ ]) ''
        services.karakeep.rss: these feeds ask RSSHub (port
        ${toString rsshub.port}) over https, which it does not speak, so they
        never read and get no bookmarks or tags:
        ${lib.concatStringsSep ", " httpsRsshubFeeds}.
        Use http://127.0.0.1:${toString rsshub.port}/<route> in
        services.karakeep.rss.feedGroups.
      '';

      assertions = [
        {
          assertion = cfg.migrateLists -> cfg.listPrefix != "";
          message = ''
            services.karakeep.rss.migrateLists needs a
            listPrefix. With an empty one every list in Karakeep would count
            as a feed's list, and all of their bookmarks would get tagged.
          '';
        }
        {
          assertion = cfg.feeds != { };
          message = ''
            services.karakeep.rss is enabled with no feeds, so
            there is nothing to poll. Name groups from feedGroups,
            for example:

              karakeep.rss.lists = [ "news" "technology" ];
          '';
        }
      ] ++ map (name: {
        assertion = feedLists ? ${name};
        message = ''
          services.karakeep.rss.lists names "${name}", but
          feedGroups has no such group. It has:
          ${lib.concatStringsSep ", " (builtins.attrNames feedLists)}.
        '';
      }) cfg.lists;

      systemd.tmpfiles.rules = [
        "d ${statePath} 0750 ${karakeep.user} users -"
      ];

      systemd.services."matrix-server-karakeep-rss" = {
        description = "Poll RSS feeds into Karakeep";
        wantedBy = [ "multi-user.target" ];
        after = [ "docker-matrix-server-karakeep.service" "network-online.target" ];
        wants = [ "network-online.target" ];

        serviceConfig = {
          User = karakeep.user;
          Group = "users";
          ExecStart = "${python}/bin/python3 ${pollerSrc}/poller.py ${pollerConfig}";
          # poller.py imports karakeep_client from beside itself.
          Environment = [ "PYTHONPATH=${pollerSrc}" ];
          SyslogIdentifier = "matrix-karakeep-rss";
          Restart = "always";
          RestartSec = "60s";
        };
      };
    })
  ];
}
