# taiga — a web app for planning projects: backlogs, sprints, boards.
#
# How it works:
#   1. Runs four containers on their own Docker network: Postgres, Redis,
#      the back end (API) and the web front end on `port`.
#   2. Uploads stay in `dataPath`/media, the database in `dataPath`/postgres.
#   3. `admin`, from the vault, is its superuser.
#
# Use it:      import it in a host: imports = [ …/modules/server/taiga ];
# Settings:    database, secretKey and admin, in the host file from the vault.
{ config, pkgs, lib, ... }:
{
  imports = [ ../common.nix ];   # the shared AppData/server folder

  options.services.taiga = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Taiga's folders belong to, who may also use docker without sudo: the machine's
        main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8009;
      description = "Host port Taiga's frontend is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/taiga";
      description = ''
        Folder where Taiga keeps its data.

        Uploaded files under media/, the database under postgres/.
      '';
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
          Name of Taiga's Postgres database.

          Private: set it in the host file from the vault.
        '';
      };

      user = lib.mkOption {
        type = lib.types.str;
        description = ''
          User Taiga logs in to its Postgres database as.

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

    secretKey = lib.mkOption {
      type = lib.types.str;
      description = ''
        Django's secret key for Taiga's back end (SECRET_KEY): it signs logins and tokens.

        Private: set it in the host file from the vault.
      '';
    };

    admin = {
      username = lib.mkOption {
        type = lib.types.str;
        description = ''
          User name of Taiga's superuser.

          Private: set it in the host file from the vault.
        '';
      };

      password = lib.mkOption {
        type = lib.types.str;
        description = ''
          Password of the superuser.

          Private: set it in the host file from the vault.
        '';
      };

      email = lib.mkOption {
        type = lib.types.str;
        description = ''
          Address of the superuser.

          Private: set it in the host file from the vault.
        '';
      };
    };
  };

  config = {
    virtualisation.docker.enable = true;
    users.users.${config.services.taiga.user}.extraGroups = [ "docker" ];

    systemd.tmpfiles.rules = [
      "d ${config.services.taiga.dataPath} 0777 ${config.services.taiga.user} users -"
      "d ${config.services.taiga.dataPath}/media 0777 ${config.services.taiga.user} users -"
      # Left as `- - - -` on purpose: the container's entrypoint owns PGDATA
      # (uid 70 in the -alpine images, 999 in the Debian ones). Pinning it to
      # the host user here makes systemd-tmpfiles chown it back on every
      # switch, and a 0700 directory owned by someone else is one Postgres
      # cannot traverse.
      "d ${config.services.taiga.dataPath}/postgres - - - -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers = {
        "matrix-server-taiga-postgres" = {
          image = "postgres:14";
          environment = {
            POSTGRES_DB = config.services.taiga.database.name;
            POSTGRES_USER = config.services.taiga.database.user;
            POSTGRES_PASSWORD = config.services.taiga.database.password;
          };
          volumes = [
            "${config.services.taiga.dataPath}/postgres:/var/lib/postgresql/data"
          ];
          extraOptions = [ "--network=taiga-net" "--network-alias=postgres" ];
        };

        "matrix-server-taiga-redis" = {
          image = "redis:6";
          extraOptions = [ "--network=taiga-net" "--network-alias=redis" ];
        };

        "matrix-server-taiga-back" = {
          image = "taigaio/taiga-back:latest";
          environment = {
            POSTGRES_DB = config.services.taiga.database.name;
            POSTGRES_HOST = "postgres";
            POSTGRES_USER = config.services.taiga.database.user;
            POSTGRES_PASSWORD = config.services.taiga.database.password;
            REDIS_HOST = "redis";
            SECRET_KEY = config.services.taiga.secretKey;
            DJANGO_SUPERUSER_USERNAME = config.services.taiga.admin.username;
            DJANGO_SUPERUSER_PASSWORD = config.services.taiga.admin.password;
            DJANGO_SUPERUSER_EMAIL = config.services.taiga.admin.email;
          };
          volumes = [
            "${config.services.taiga.dataPath}/media:/taiga/media"
          ];
          extraOptions = [ "--network=taiga-net" "--network-alias=taiga-back" ];
          dependsOn = [
            "matrix-server-taiga-postgres"
            "matrix-server-taiga-redis"
          ];
        };

        "matrix-server-taiga-front" = {
          image = "taigaio/taiga-front:latest";
          environment = {
            API_URL = "http://localhost:8000/api/v1";
          };
          ports = [ "${toString config.services.taiga.port}:80" ];
          extraOptions = [ "--network=taiga-net" "--network-alias=taiga-front" ];
          dependsOn = [
            "matrix-server-taiga-back"
          ];
        };
      };
    };

    # oci-containers' generated units are named docker-<container name>; make
    # each of them wait for the shared network they all join.
    systemd.services = {
      "docker-network-taiga-net" = {
        description = "Create docker network for Taiga containers";
        after = [ "docker.service" ];
        requires = [ "docker.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "-${pkgs.docker}/bin/docker network create taiga-net";
          ExecStop = "${pkgs.docker}/bin/docker network rm taiga-net";
        };
      };
    } // lib.genAttrs
      [
        "docker-matrix-server-taiga-postgres"
        "docker-matrix-server-taiga-redis"
        "docker-matrix-server-taiga-back"
        "docker-matrix-server-taiga-front"
      ]
      (name: {
        after = [ "docker-network-taiga-net.service" ];
        requires = [ "docker-network-taiga-net.service" ];
      });

    networking.firewall.allowedTCPPorts = lib.optionals config.services.taiga.openFirewall [ config.services.taiga.port ];
  };
}
