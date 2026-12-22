# karakeep — a web app that saves bookmarks and keeps a copy of each page.
#
# How it works:
#   1. Runs three containers on their own Docker network: the app, a headless
#      Chrome that fetches and saves pages, and Meilisearch for search.
#   2. Everything is kept in `dataPath` (data/ and meilisearch/).
#   3. rss.nix can add new RSS feed entries to it as bookmarks.
#
# Use it:      import it in a host: imports = [ …/modules/server/karakeep ];
# Settings:    meiliMasterKey and nextauthSecret, in the host file from the
#              vault (and apiKey, for rss.nix and the Matrix link collector).
{ config, pkgs, lib, ... }:
{
  imports = [ ../common.nix ];   # the shared AppData/server folder

  options.services.karakeep = {
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = ''
        This machine's Tailscale address, Karakeep's own address in its links (NEXTAUTH_URL). Set it
        in the host file (from the vault).
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Karakeep's folders belong to, who may also use docker without sudo; its RSS feeds
        (rss.nix) run as them: the machine's main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8005;
      description = "Host port Karakeep's web UI is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/karakeep";
      description = ''
        Folder where Karakeep keeps its data.

        Bookmarks, saved pages and files under data/, the search index under
        meilisearch/.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "ghcr.io/karakeep-app/karakeep:release";
      description = "Container image for the app.";
    };

    chromeImage = lib.mkOption {
      type = lib.types.str;
      default = "ghcr.io/karakeep-app/karakeep-chrome:release";
      description = ''
        Headless Chrome image used to fetch and save pages.

        Upstream's own image. The old gcr.io/zenika-hub/alpine-chrome no
        longer pulls ("This API method requires billing to be enabled").
      '';
    };

    meilisearchImage = lib.mkOption {
      type = lib.types.str;
      default = "getmeili/meilisearch:v1.13.3";
      description = "Image for the full-text search index.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` in the firewall.";
    };

    meiliMasterKey = lib.mkOption {
      type = lib.types.str;
      description = ''
        Master key of the Meilisearch search index (MEILI_MASTER_KEY).

        Private: set it in the host file from the vault.
      '';
    };

    nextauthSecret = lib.mkOption {
      type = lib.types.str;
      description = ''
        Secret Karakeep signs its logins with (NEXTAUTH_SECRET).

        Private: set it in the host file from the vault.
      '';
    };

    apiKey = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Karakeep API key, for what files into it: rss.nix and the Matrix link collector.

        Karakeep cannot make one over its API: create it in the web UI under
        Settings, API Keys, and paste it into the vault. Private: set it in
        the host file from the vault.
      '';
    };
  };

  config = {
    virtualisation.docker.enable = true;
    users.users.${config.services.karakeep.user}.extraGroups = [ "docker" ];

    systemd.tmpfiles.rules = [
      "d ${config.services.karakeep.dataPath} 0777 ${config.services.karakeep.user} users -"
      "d ${config.services.karakeep.dataPath}/data 0777 ${config.services.karakeep.user} users -"
      "d ${config.services.karakeep.dataPath}/meilisearch 0777 ${config.services.karakeep.user} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers = {
        "matrix-server-karakeep" = {
          image = config.services.karakeep.image;
          ports = [ "${toString config.services.karakeep.port}:3000" ];
          volumes = [ "${config.services.karakeep.dataPath}/data:/data" ];
          environment = {
            MEILI_ADDR = "http://meilisearch:7700";
            MEILI_MASTER_KEY = config.services.karakeep.meiliMasterKey;
            BROWSER_WEB_URL = "http://chrome:9222";
            DATA_DIR = "/data";
            NEXTAUTH_SECRET = config.services.karakeep.nextauthSecret;
            NEXTAUTH_URL = "http://${config.services.karakeep.address}:${toString config.services.karakeep.port}";
          };
          extraOptions = [ "--network=karakeep-net" "--network-alias=karakeep" ];
          dependsOn = [ "matrix-server-karakeep-chrome" "matrix-server-karakeep-meilisearch" ];
        };

        "matrix-server-karakeep-chrome" = {
          image = config.services.karakeep.chromeImage;
          # Matches upstream compose; the image entrypoint supplies the
          # --remote-debugging-* flags that BROWSER_WEB_URL connects to.
          cmd = [
            "--disable-gpu"
            "--disable-dev-shm-usage"
            "--hide-scrollbars"
            "--disable-blink-features=AutomationControlled"
            "--window-size=1440,900"
          ];
          # upstream sets `init: true`; Chrome leaves zombie children without it
          extraOptions = [ "--network=karakeep-net" "--network-alias=chrome" "--init" ];
        };

        "matrix-server-karakeep-meilisearch" = {
          image = config.services.karakeep.meilisearchImage;
          volumes = [ "${config.services.karakeep.dataPath}/meilisearch:/meili_data" ];
          environment = {
            MEILI_MASTER_KEY = config.services.karakeep.meiliMasterKey;
            MEILI_NO_ANALYTICS = "true";
          };
          extraOptions = [ "--network=karakeep-net" "--network-alias=meilisearch" ];
        };
      };
    };

    systemd.services = lib.mkMerge [
      {
        "docker-network-karakeep-net" = {
          description = "Create docker network for Karakeep containers";
          after = [ "docker.service" ];
          requires = [ "docker.service" ];
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "-${pkgs.docker}/bin/docker network create karakeep-net";
            ExecStop = "${pkgs.docker}/bin/docker network rm karakeep-net";
          };
        };
      }

      (lib.genAttrs
        [
          "docker-matrix-server-karakeep"
          "docker-matrix-server-karakeep-chrome"
          "docker-matrix-server-karakeep-meilisearch"
        ]
        (name: {
          after = [ "docker-network-karakeep-net.service" ];
          requires = [ "docker-network-karakeep-net.service" ];
        }))
    ];

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.karakeep.openFirewall [ config.services.karakeep.port ];
  };
}
