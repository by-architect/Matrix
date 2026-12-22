# rsshub — RSS feeds for sites that have none (RSSHub).
#
# How it works:
#   1. Runs the RSSHub container. A request to http://<host>:<port>/<route>
#      returns a feed made from that site, for example /github/issue/<owner>/
#      <repo> or /telegram/channel/<name>. Every route: https://docs.rsshub.app
#   2. Keeps nothing on disk: the pages it fetches are cached in memory for
#      `cacheSeconds`, so a feed that several readers ask for is fetched once.
#   3. Its feeds go wherever any feed goes: services.karakeep.rss.feedGroups for the
#      Karakeep poller (http://127.0.0.1:<port>/<route> on this machine), or
#      a reader on another machine over the tailnet.
#   4. A few sites need a browser to read; `browser = true` runs the image
#      that has Chromium inside (about 500 MB instead of 130 MB).
#
# Use it:      import it in a host: imports = [ …/modules/server/rsshub ];
# Settings:    keys for routes that need one (YouTube, Twitter, …) go in
#              `environment`, read from the vault in the host file.
{ config, pkgs, lib, ... }:
let
  appName = "rsshub";
  cfg = config.services.${appName};
  internalPort = 1200;
  # Free among every server app's default port, so turning it on anywhere
  # clashes with nothing. A host still names its own, like every other app.
  externalPort = 8014;
  # RSSHub tags each daily build with its date; `latest` would turn a restart
  # into an unplanned upgrade (and `matrix health check-version` fails it).
  # The browser image is the same build with Chromium inside.
  version = "2026-10-07";
in
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.${appName} = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user who may use docker without sudo, to manage RSSHub's container: the machine's main
        user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = externalPort;
      description = ''
        Port RSSHub answers on.

        A feed is http://<this machine>:<port>/<route>.
      '';
    };

    browser = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Use the image with a Chromium browser inside.

        Only some routes need it (sites that build their pages with
        JavaScript); their docs say "requires puppeteer". The image is about
        500 MB instead of 130 MB.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "diygod/rsshub:${lib.optionalString cfg.browser "chromium-bundled-"}${version}";
      defaultText = lib.literalExpression ''"diygod/rsshub:${version}" (with "chromium-bundled-" before the date when browser is on)'';
      description = ''
        Container image, pinned to a dated build.

        RSSHub publishes one build a day, tagged with its date. To update,
        pick a newer date from hub.docker.com/r/diygod/rsshub/tags.
      '';
    };

    cacheSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 600;
      description = ''
        How long a fetched feed is kept and served again, in seconds.

        Readers asking within this time get the same feed without RSSHub
        asking the site again, which keeps the sites from rate-limiting it.
      '';
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = lib.literalExpression ''{ YOUTUBE_KEY = vault."matrix-key-rsshub_youtube".key; }'';
      description = ''
        More settings for RSSHub, as environment variables.

        Routes that need an account or an API key read them from here (each
        route's page in the docs names its variable). Values end up in
        /nix/store, like every app secret here.
      '';
    };

  };

  config = {
    # openFirewall is NixOS's own option (it has a rsshub module too, left off):
    # this one runs in Docker, with the port open unless the host says no.
    services.${appName}.openFirewall = lib.mkDefault true;

    virtualisation.docker.enable = true;
    users.users.${cfg.user}.extraGroups = [ "docker" ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers."matrix-server-${appName}" = {
        image = cfg.image;
        ports = [ "${toString cfg.port}:${toString internalPort}" ];
        environment = {
          NODE_ENV = "production";
          PORT = toString internalPort;
          # Memory, not Redis: one process reading a handful of feeds does
          # not need a second container, and nothing is lost on a restart
          # that the next request does not fetch again.
          CACHE_TYPE = "memory";
          CACHE_EXPIRE = toString cfg.cacheSeconds;
        } // cfg.environment;
      };
    };

    networking.firewall.allowedTCPPorts = lib.optionals cfg.openFirewall [ cfg.port ];
  };
}
