# nextcloud — your own cloud: files, calendars, contacts and tasks.
#
# How it works:
#   1. Runs Nextcloud in Docker with Postgres, Redis and a cron container, on
#      their own network. Nextcloud's own state stays in `dataPath`.
#   2. The admin account is made on first install, from the vault.
#   3. On each start a setup service turns on cron jobs, applies `domains`,
#      adds the other `users`, and rescans their folders.
#   4. `storageRoot` / `storageMounts` show host folders in a user's files.
#
# Use it:      import it in a host: imports = [ …/modules/server/nextcloud ];
# Settings:    admin, database and the password of each of `users`, in the
#              host file from the vault.
{ config, pkgs, lib, ... }:
let

  cfg = config.services.nextcloud;

  # Nextcloud refuses to run occ *at all* while the data directory is
  # world-readable — it aborts with "Environment not properly prepared" before
  # loading any command — so the flag that disables that check cannot itself be
  # set with `occ config:system:set`. It has to be in place before the app
  # boots, which means a config file: the image merges every
  # /var/www/html/config/*.config.php over config.php, and this sorts last.
  #
  # The data directory is a bind mount the host user also needs to reach, so it
  # is deliberately left at 0777 rather than the 0770 the check demands.
  permissionsConfig = pkgs.writeText "zz-matrix.config.php" ''
    <?php
    $CONFIG = array (
      'check_data_directory_permissions' => false,
    );
  '';

  # Every storageMounts entry across every configured user, flattened to
  # (username, folder name, host path) triples — the shape both the volume
  # list and the ACL rules need, and the only reason `users` is walked twice
  # below instead of once.
  allStorageMounts = lib.flatten (lib.mapAttrsToList
    (username: userCfg: lib.mapAttrsToList
      (name: path: { inherit username name path; })
      userCfg.storageMounts)
    cfg.users);

  # (username, relative path) pairs for every exclusion. Mounted last so they
  # sit on top of whatever root or named mount exposed them.
  allStorageExcludes = lib.flatten (lib.mapAttrsToList
    (username: userCfg: map (rel: { inherit username rel; }) userCfg.storageExclude)
    cfg.users);

  # The same for storageRoot: (username, host path) pairs for every user that
  # sets one. Kept separate from allStorageMounts because these mount at
  # files/ itself rather than files/<name>.
  allStorageRoots = lib.mapAttrsToList
    (username: userCfg: { inherit username; path = userCfg.storageRoot; })
    (lib.filterAttrs (_: userCfg: userCfg.storageRoot != null) cfg.users);

  # Upstream's compose file is explicit that the cron container's volume
  # config must match the app's exactly — cron.php runs against the same
  # installation, so a mismatch means it silently operates on a second,
  # empty Nextcloud tree.
  # Nextcloud's data directory is NOT a folder you drop files into — it is its
  # internal layout, and the only files it ever shows a user live under
  # <datadir>/<username>/files/. Pointing the data directory straight at a
  # personal tree therefore displays nothing: the files sit at the root, where
  # Nextcloud never looks, and it litters the tree with appdata_*/ and
  # per-user directories besides.
  #
  # So the data directory stays private, and each user's tree is mounted
  # inside *that user's* files/ directory instead, where the scanner picks it
  # up as a normal folder.
  nextcloudVolumes = [
    "${cfg.dataPath}/html:/var/www/html"
    "${cfg.dataPath}/data:/var/www/html/data"
  ] ++ map
    (r: "${r.path}:/var/www/html/data/${r.username}/files")
    allStorageRoots
  ++ map
    (m: "${m.path}:/var/www/html/data/${m.username}/files/${m.name}")
    allStorageMounts
  ++ map
    # Docker applies mounts shortest-path-first, so these land on top of the
    # root or named mount that would otherwise expose them.
    (e: "${pkgs.emptyDirectory}:/var/www/html/data/${e.username}/files/${e.rel}:ro")
    allStorageExcludes
  ++ [
    "${permissionsConfig}:/var/www/html/config/zz-matrix.config.php:ro"
  ];

  dbEnvironment = {
    POSTGRES_DB = cfg.database.name;
    POSTGRES_USER = cfg.database.user;
    POSTGRES_PASSWORD = cfg.database.password;
  };

  occ = "${pkgs.docker}/bin/docker exec --user www-data matrix-server-nextcloud php occ";
in
{
  # The agent's Nextcloud tools (calendar, tasks, contacts, files, search):
  # services.nextcloud.agentTools.
  imports = [ ../common.nix ];   # the shared AppData/server folder

  options.services.nextcloud = {
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = ''
        This machine's Tailscale address: a name Nextcloud may be reached by, and its link address
        while `domains` is empty. Set it in the host file (from the vault).
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Nextcloud's folders belong to, who may also use docker without sudo: the
        machine's main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8012;
      description = "Host port Nextcloud is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/nextcloud";
      description = ''
        Folder for Nextcloud's own state.

        The app files (html/), its data folder (data/) and the Postgres
        database (postgres/). User files come from `storageRoot` and
        `storageMounts` in `users`.
      '';
    };

    users = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          password = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              Password to create this account with.

              Null for the admin account (`admin.username`): the container
              makes that one on first install. Every other account is made by
              the setup service (`occ user:add`) when it is missing. The
              password ends up in the Nix store as plain text. Private: set it
              in the host file from the vault.
            '';
          };

          isAdmin = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Add this user to the admin group when the account is created.

              No effect on the entry with `password = null`, which this module
              never creates.
            '';
          };

          storageRoot = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            example = "/mnt/local-storage-guest";
            description = ''
              Host folder shown as this user's whole Nextcloud files area.

              Nextcloud indexes everything in it, so hide app data with
              `storageExclude`. Works together with `storageMounts`; a mount
              named like a folder already in this root hides that folder.
            '';
          };

          storageExclude = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "Data" "Programs/Android" ];
            description = ''
              Paths inside this user's files to hide from Nextcloud.

              Relative to the files/ root; works for `storageRoot` and
              `storageMounts`. Nextcloud has no exclude setting, so an empty
              read-only folder is mounted over each path: it shows up empty and
              its contents are never indexed. Typical use: Storage/Data, which
              holds every server app's database.
            '';
          };

          storageMounts = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            default = { };
            example = lib.literalExpression ''
              {
                Documents = "/home/riley/Storage/Documents";
                Pictures = "/home/riley/Storage/Pictures";
              }
            '';
            description = ''
              Host folders to show inside this user's files, as name -> path.

              Mount single folders, not a whole home-like tree: Nextcloud
              indexes everything below a mount, including app data such as its
              own database when `dataPath` is inside it.
            '';
          };
        };
      });
      default = { };
      example = lib.literalExpression ''
        {
          # The admin account (admin.username) — created at install time, so
          # no password here, just the mounts to give it.
          riley = {
            storageMounts.Documents = "/home/riley/Storage/Documents";
          };
          alice = {
            password = "changeme";
            storageMounts.Pictures = "/home/alice/Storage/Pictures";
          };
        }
      '';
      description = ''
        Nextcloud accounts to set up, keyed by Nextcloud user ID.

        The ID is the one `occ user:list` shows. Add the admin account
        (`admin.username`) with `password = null` to give it folders; every
        other entry is created at boot with its password.
      '';
    };

    admin = {
      username = lib.mkOption {
        type = lib.types.str;
        description = ''
          Name of the admin account, made on first install.

          Private: set it in the host file from the vault.
        '';
      };

      password = lib.mkOption {
        type = lib.types.str;
        description = ''
          Password of the admin account.

          Private: set it in the host file from the vault.
        '';
      };
    };

    database = {
      name = lib.mkOption {
        type = lib.types.str;
        description = ''
          Name of Nextcloud's Postgres database.

          Private: set it in the host file from the vault.
        '';
      };

      user = lib.mkOption {
        type = lib.types.str;
        description = ''
          User Nextcloud logs in to its Postgres database as.

          Private: set it in the host file from the vault.
        '';
      };

      password = lib.mkOption {
        type = lib.types.str;
        description = ''
          Password of that database user.

          Private: set it in the host file from the vault.
        '';
      };
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "nextcloud:32-apache";
      description = ''
        Container image, shared by the app and cron containers.

        Pinned, not ":latest": the image runs `occ upgrade` on every start and
        refuses to skip a major version, so a floating tag would one day stop
        it from starting. Upgrade by hand, one major version at a time.
      '';
    };

    postgresImage = lib.mkOption {
      type = lib.types.str;
      default = "postgres:16-alpine";
      description = "Image for the database container.";
    };

    redisImage = lib.mkOption {
      type = lib.types.str;
      default = "redis:7-alpine";
      description = "Image for the cache and file-locking container.";
    };

    domains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "mjolnir.tail072d3d.ts.net" "nextcloud.example.com" ];
      description = ''
        Extra host names Nextcloud may be reached at.

        The Tailscale IP and localhost are always allowed. Nextcloud answers
        any other name with an "untrusted domain" page, even when DNS
        resolves it. Put the main name first: it is used for links
        (OVERWRITECLIURL).
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` in the firewall.";
    };
  };

  config = {
    virtualisation.docker.enable = true;
    users.users.${cfg.user}.extraGroups = [ "docker" ];

    systemd.tmpfiles.rules = [
      "d ${cfg.dataPath} 0755 ${cfg.user} users -"
      # The container installs and runs as www-data (uid 33 on the Debian
      # variants); these are bind mounts owned by the host user, so they have
      # to be world-writable or `occ maintenance:install` fails outright.
      "d ${cfg.dataPath}/html 0777 ${cfg.user} users -"
      # Nextcloud's private data folder: world-writable for the same reason.
      # Users' own folders are NOT; they get an ACL for www-data below.
      "d ${cfg.dataPath}/data 0777 ${cfg.user} users -"
      # Nextcloud refuses to start without this marker ("Your data directory
      # is invalid") and does not write it into a folder that already exists.
      # `f` only writes it when it is missing.
      "f ${cfg.dataPath}/data/.ncdata 0644 ${cfg.user} users - # Nextcloud data directory"
    ] ++ map
      # Each exposed folder keeps its own ownership; www-data (uid 33) reaches
      # it through an ACL rather than being made world-writable.
      # `m::rwx` is not redundant. A POSIX ACL mask caps every named entry,
      # and it is derived from the directory's group bits — so on a 0755
      # directory the mask is r-x and the u:33 grant silently degrades to
      # "#effective:r-x". Nextcloud then refuses to scan with "User folder is
      # not writable". Setting the mask explicitly is what makes the grant
      # take effect; it does not widen access for anyone else, since the
      # group entry stays r-x.
      (m: "a+ ${m.path} - - - - u:33:rwX,m::rwx,d:u:33:rwX,d:m::rwx")
      (allStorageMounts ++ allStorageRoots)
    ++ [
      # Left as `- - - -` on purpose: the container's entrypoint owns PGDATA
      # (uid 70 in the -alpine images, 999 in the Debian ones). Pinning it to
      # the host user here makes systemd-tmpfiles chown it back on every
      # switch, and a 0700 directory owned by someone else is one Postgres
      # cannot traverse.
      "d ${cfg.dataPath}/postgres - - - -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers = {
        matrix-server-nextcloud-postgres = {
          image = cfg.postgresImage;
          environment = dbEnvironment;
          volumes = [ "${cfg.dataPath}/postgres:/var/lib/postgresql/data" ];
          extraOptions = [ "--network=nextcloud-net" "--network-alias=postgres" ];
        };

        matrix-server-nextcloud-redis = {
          image = cfg.redisImage;
          extraOptions = [ "--network=nextcloud-net" "--network-alias=redis" ];
        };

        matrix-server-nextcloud = {
          image = cfg.image;
          ports = [ "${toString cfg.port}:80" ];
          volumes = nextcloudVolumes;
          environment = dbEnvironment // {
            POSTGRES_HOST = "postgres";
            # Setting REDIS_HOST is enough for the image to wire redis up as
            # both the memcache and the distributed file-locking backend.
            REDIS_HOST = "redis";

            # Admin user and database credentials all being present *before*
            # first launch is what makes the entrypoint run an unattended
            # `occ maintenance:install` instead of dropping to the web wizard.
            NEXTCLOUD_ADMIN_USER = cfg.admin.username;
            NEXTCLOUD_ADMIN_PASSWORD = cfg.admin.password;

            # Every name the server may be reached by, space-separated, with
            # and without the port (the browser sends host:port). Read only at
            # first install; the setup service re-applies the list on each start.
            NEXTCLOUD_TRUSTED_DOMAINS = lib.concatStringsSep " " ([
              "${cfg.address}:${toString cfg.port}"
              cfg.address
              "localhost"
            ] ++ lib.concatMap
              (d: [ d "${d}:${toString cfg.port}" ])
              cfg.domains);
            # Used to build links in emails and by occ, which has no incoming
            # request to infer the host from.
            OVERWRITECLIURL =
              let host = if cfg.domains == [ ]
                         then cfg.address
                         else builtins.head cfg.domains;
              in "http://${host}:${toString cfg.port}";

            PHP_MEMORY_LIMIT = "1G";
            PHP_UPLOAD_LIMIT = "16G";
          };
          dependsOn = [ "matrix-server-nextcloud-postgres" "matrix-server-nextcloud-redis" ];
          extraOptions = [ "--network=nextcloud-net" "--network-alias=app" ];
        };

        # Same image, different entrypoint: /cron.sh is `busybox crond -f`,
        # driving the image's own `*/5 * * * * php -f cron.php` crontab.
        # Overriding the entrypoint bypasses entrypoint.sh entirely, so this
        # container needs no install/database environment of its own.
        matrix-server-nextcloud-cron = {
          image = cfg.image;
          entrypoint = "/cron.sh";
          volumes = nextcloudVolumes;
          dependsOn = [ "matrix-server-nextcloud-postgres" "matrix-server-nextcloud-redis" "matrix-server-nextcloud" ];
          extraOptions = [ "--network=nextcloud-net" "--network-alias=cron" ];
        };
      };
    };

    systemd.services = {
      "docker-network-nextcloud-net" = {
        description = "Create docker network for Nextcloud containers";
        after = [ "docker.service" ];
        requires = [ "docker.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "-${pkgs.docker}/bin/docker network create nextcloud-net";
          ExecStop = "${pkgs.docker}/bin/docker network rm nextcloud-net";
        };
      };

      # Neither the Dockerfile nor entrypoint.sh ever runs `occ
      # background:cron`, so a stock install leaves background jobs in AJAX
      # mode and quietly ignores the cron container above — jobs then only
      # advance while somebody has a browser tab open. Flip it once the
      # install has actually completed. Every command here is idempotent, so
      # this can safely re-run on each boot.
      matrix-server-nextcloud-setup = {
        description = "Finish Nextcloud setup (users, storage mounts, cron-mode background jobs)";
        after = [ "docker-matrix-server-nextcloud.service" ];
        requires = [ "docker-matrix-server-nextcloud.service" ];
        wantedBy = [ "multi-user.target" ];
        path = with pkgs; [ docker coreutils gnugrep ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          for _ in $(seq 1 60); do
            if ${occ} status 2>/dev/null | grep -q 'installed: true'; then
              ${occ} background:cron
              ${occ} config:system:set default_phone_region --value=TR
              ${occ} config:system:set maintenance_window_start --type=integer --value=2

              # NEXTCLOUD_TRUSTED_DOMAINS only takes effect during the initial
              # install — an existing instance keeps whatever is in its
              # config.php, so adding a hostname to the Nix option would
              # otherwise show "Access through untrusted domain" forever.
              # Rewrite the list from the module on every start so the option
              # is authoritative rather than a one-shot default.
              ${lib.concatStringsSep "\n              " (lib.imap0
                (i: d: "${occ} config:system:set trusted_domains ${toString i} --value=${lib.escapeShellArg d}")
                ([
                  "${cfg.address}:${toString cfg.port}"
                  cfg.address
                  "localhost"
                ] ++ lib.concatMap
                  (d: [ d "${d}:${toString cfg.port}" ])
                  cfg.domains))}

              # `occ user:add` refuses to overwrite an existing account, so
              # checking `user:info` first is what makes this idempotent
              # across restarts. The entry with `password = null` (the admin
              # account) is skipped entirely — the container's entrypoint
              # already created it from NEXTCLOUD_ADMIN_USER on first install.
              ${lib.concatStringsSep "\n              " (lib.mapAttrsToList
                (username: userCfg: lib.optionalString (userCfg.password != null) ''
                  if ! ${occ} user:info ${lib.escapeShellArg username} >/dev/null 2>&1; then
                    OC_PASS=${lib.escapeShellArg userCfg.password} ${pkgs.docker}/bin/docker exec --user www-data -e OC_PASS matrix-server-nextcloud php occ user:add --password-from-env${lib.optionalString userCfg.isAdmin " --group admin"} ${lib.escapeShellArg username}
                  fi
                '')
                cfg.users)}

              # A bind mount appearing under files/ is invisible until it is
              # indexed — Nextcloud lists from its database, not the disk.
              ${lib.concatStringsSep "\n              " (lib.mapAttrsToList
                (username: userCfg: lib.optionalString
                  (userCfg.storageMounts != { } || userCfg.storageRoot != null) ''
                  ${occ} files:scan ${lib.escapeShellArg username} || true
                '')
                cfg.users)}
              exit 0
            fi
            sleep 5
          done
          echo "Nextcloud did not finish installing within 5 minutes;" \
               "background jobs are still in AJAX mode." >&2
          exit 1
        '';
      };
    } // lib.genAttrs
      [
        "docker-matrix-server-nextcloud-postgres"
        "docker-matrix-server-nextcloud-redis"
        "docker-matrix-server-nextcloud"
        "docker-matrix-server-nextcloud-cron"
      ]
      (name: {
        after = [ "docker-network-nextcloud-net.service" ];
        requires = [ "docker-network-nextcloud-net.service" ];
      });

    networking.firewall.allowedTCPPorts =
      lib.optionals cfg.openFirewall [ cfg.port ];
  };
}

