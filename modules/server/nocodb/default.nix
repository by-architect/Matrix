# nocodb — a web app that shows a database as spreadsheets you can edit.
#
# How it works:
#   1. Runs NocoDB, a worker for background jobs, Postgres and Redis in
#      Docker, on their own network. Their data stays in `dataPath`.
#   2. `admin`, from the vault, is its super-admin.
#
# Use it:      import it in a host: imports = [ …/modules/server/nocodb ];
# Settings:    database, authJwtSecret and admin, in the host file from the
#              vault.
{ config, pkgs, lib, ... }:
{
  imports = [ ../common.nix ];   # the shared AppData/server folder

  options.services.nocodb = {
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = ''
        This machine's Tailscale address, NocoDB's own address in its links (NC_SITE_URL). Set it in
        the host file (from the vault).
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user NocoDB's folders belong to, who may also use docker without sudo: the machine's
        main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8013;
      description = "Host port NocoDB's web UI is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/nocodb";
      description = ''
        Folder where NocoDB keeps its data.

        Attachments and app files under data/, the database under postgres/,
        the cache under redis/.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "nocodb/nocodb:2026.08.1";
      description = ''
        Container image, shared by the app and the worker.

        Pinned: NocoDB updates its database layout on start, so a floating
        tag would upgrade it on any restart.
      '';
    };

    postgresImage = lib.mkOption {
      type = lib.types.str;
      default = "postgres:17-alpine";
      description = "Image for the metadata database container.";
    };

    redisImage = lib.mkOption {
      type = lib.types.str;
      default = "redis:7-alpine";
      description = "Image for the cache container.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` in the firewall.";
    };

    database = {
      name = lib.mkOption {
        type = lib.types.str;
        description = ''
          Name of NocoDB's Postgres database (its metadata).

          Private: set it in the host file from the vault.
        '';
      };

      user = lib.mkOption {
        type = lib.types.str;
        description = ''
          User NocoDB logs in to its Postgres database as.

          Private: set it in the host file from the vault.
        '';
      };

      password = lib.mkOption {
        type = lib.types.str;
        description = ''
          Password of that database user; URL-safe, as it goes into NC_DB as it is.

          Private: set it in the host file from the vault.
        '';
      };
    };

    authJwtSecret = lib.mkOption {
      type = lib.types.str;
      description = ''
        Secret NocoDB signs its logins with (NC_AUTH_JWT_SECRET).

        Private: set it in the host file from the vault.
      '';
    };

    admin = {
      email = lib.mkOption {
        type = lib.types.str;
        description = ''
          Address of NocoDB's super-admin, its login.

          Private: set it in the host file from the vault.
        '';
      };

      password = lib.mkOption {
        type = lib.types.str;
        description = ''
          Password of the super-admin: 8 characters at least, with an uppercase letter, a digit and a symbol.

          Private: set it in the host file from the vault.
        '';
      };
    };
  };

  config = {
    virtualisation.docker.enable = true;
    users.users.${config.services.nocodb.user}.extraGroups = [ "docker" ];

    systemd.tmpfiles.rules = [
      "d ${config.services.nocodb.dataPath} 0777 ${config.services.nocodb.user} users -"
      "d ${config.services.nocodb.dataPath}/data 0777 ${config.services.nocodb.user} users -"
      "d ${config.services.nocodb.dataPath}/redis 0777 ${config.services.nocodb.user} users -"
      # Left as `- - - -` on purpose: the container's entrypoint owns PGDATA
      # (uid 70 in the -alpine images, 999 in the Debian ones). Pinning it to
      # the host user here makes systemd-tmpfiles chown it back on every
      # switch, and a 0700 directory owned by someone else is one Postgres
      # cannot traverse.
      "d ${config.services.nocodb.dataPath}/postgres - - - -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers = {
        "matrix-server-nocodb-postgres" = {
          image = config.services.nocodb.postgresImage;
          environment = {
            POSTGRES_DB = config.services.nocodb.database.name;
            POSTGRES_USER = config.services.nocodb.database.user;
            POSTGRES_PASSWORD = config.services.nocodb.database.password;
          };
          volumes = [ "${config.services.nocodb.dataPath}/postgres:/var/lib/postgresql/data" ];
          extraOptions = [ "--network=nocodb-net" "--network-alias=postgres" ];
        };

        "matrix-server-nocodb-redis" = {
          image = config.services.nocodb.redisImage;
          volumes = [ "${config.services.nocodb.dataPath}/redis:/data" ];
          extraOptions = [ "--network=nocodb-net" "--network-alias=redis" ];
        };

        "matrix-server-nocodb" = {
          image = config.services.nocodb.image;
          ports = [ "${toString config.services.nocodb.port}:8080" ];
          environment = {
            # NocoDB takes its metadata database as one connection string
            # rather than discrete variables. The password lands in this query
            # string unescaped, which is why database.password is
            # generated url-safe — a `&` or `=` would truncate the credentials.
            NC_DB = "pg://postgres:5432?u=${config.services.nocodb.database.user}&p=${config.services.nocodb.database.password}&d=${config.services.nocodb.database.name}";
            NC_REDIS_URL = "redis://redis:6379";
            NC_AUTH_JWT_SECRET = config.services.nocodb.authJwtSecret;
            # Used to build invite links, password resets and webhook
            # callbacks. It has to be the address users actually reach, not the
            # container's own port, or every emailed link points nowhere.
            NC_SITE_URL = "http://${config.services.nocodb.address}:${toString config.services.nocodb.port}";
            NC_DISABLE_MUX = "true";
            NC_DISABLE_TELE = "true";
            # Recovery super-admin, shared with every other server app.
            # NocoDB is the strictest of them: it rejects passwords shorter
            # than 8 characters or missing an uppercase letter, digit or
            # symbol, so admin.password is made to clear that bar.
            NC_ADMIN_EMAIL = config.services.nocodb.admin.email;
            NC_ADMIN_PASSWORD = config.services.nocodb.admin.password;
          };
          volumes = [ "${config.services.nocodb.dataPath}/data:/usr/app/data" ];
          extraOptions = [ "--network=nocodb-net" "--network-alias=nocodb" ];
          dependsOn = [ "matrix-server-nocodb-postgres" "matrix-server-nocodb-redis" ];
        };

        # Background jobs — imports, webhooks, outbound mail — run in a second
        # container off the same image and data directory. The single-container
        # `docker run` in upstream's README omits it, and without it those jobs
        # are queued and never run.
        "matrix-server-nocodb-worker" = {
          image = config.services.nocodb.image;
          environment = {
            NC_DB = "pg://postgres:5432?u=${config.services.nocodb.database.user}&p=${config.services.nocodb.database.password}&d=${config.services.nocodb.database.name}";
            NC_REDIS_URL = "redis://redis:6379";
            NC_AUTH_JWT_SECRET = config.services.nocodb.authJwtSecret;
            NC_SITE_URL = "http://${config.services.nocodb.address}:${toString config.services.nocodb.port}";
            NC_DISABLE_MUX = "true";
            NC_DISABLE_TELE = "true";
            NC_WORKER_CONTAINER = "true";
          };
          volumes = [ "${config.services.nocodb.dataPath}/data:/usr/app/data" ];
          extraOptions = [ "--network=nocodb-net" "--network-alias=nocodb-worker" ];
          dependsOn = [
            "matrix-server-nocodb-postgres"
            "matrix-server-nocodb-redis"
            "matrix-server-nocodb"
          ];
        };
      };
    };

    systemd.services = lib.mkMerge [
      {
        "docker-network-nocodb-net" = {
          description = "Create docker network for NocoDB containers";
          after = [ "docker.service" ];
          requires = [ "docker.service" ];
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "-${pkgs.docker}/bin/docker network create nocodb-net";
            ExecStop = "${pkgs.docker}/bin/docker network rm nocodb-net";
          };
        };

        # Upstream gates the worker on a healthcheck against the app container,
        # which oci-containers' dependsOn cannot express — it only orders
        # startup. Let the worker retry instead of failing outright while the
        # app is still running its first-boot migrations.
        "docker-matrix-server-nocodb-worker".serviceConfig = {
          Restart = lib.mkOverride 90 "always";
          RestartSec = 10;
        };
      }

      # mkMerge, not `//` — `//` silently drops whichever definition it
      # overwrites, which would take the worker's Restart with it.
      (lib.genAttrs
        [
          "docker-matrix-server-nocodb-postgres"
          "docker-matrix-server-nocodb-redis"
          "docker-matrix-server-nocodb"
          "docker-matrix-server-nocodb-worker"
        ]
        (name: {
          after = [ "docker-network-nocodb-net.service" ];
          requires = [ "docker-network-nocodb-net.service" ];
        }))
    ];

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.nocodb.openFirewall [ config.services.nocodb.port ];
  };
}
