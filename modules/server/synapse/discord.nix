# discord — the mautrix-discord bridge: your Discord DMs and servers as Matrix
# rooms, past the provider's block.
#
# How it works:
#   1. Runs mautrix-discord in Docker, next to Synapse. It logs in as your own
#      Discord account (puppeting), so DMs, group chats and every server you
#      are in are bridged — no bot to add to a server.
#   2. Before Synapse starts, a setup unit makes the bridge's config and
#      registration.yaml and fills in this server's details.
#   3. Discord is blocked here by the site name, so the bridge's Discord
#      connections go through the DPI proxy (`proxy`, from
#      services.dpi-proxy): its own `proxy` setting covers the
#      logged-in session, and HTTPS_PROXY covers the QR login and media
#      downloads, which use Go's defaults. Synapse is reached directly.
#   4. You link your Discord by chatting with @discordbot (search does not
#      find bridge bots: start a chat with its full ID) and sending `login`,
#      then scanning the code with the Discord app on your phone.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/discord.nix ];
#              and the DPI proxy on Docker's bridge address: import
#              modules/system/services/dpi-proxy, services.dpi-proxy.listen = "172.17.0.1";
# Settings:    none from the vault
{ config, pkgs, lib, ... }:
let
  synapse = config.services.synapse;
  cfg = synapse.bridges.discord;
  cfgPath = "${synapse.dataPath}/discord";
  serverName = synapse.serverName;
  port = 29334;
  containerUnit = "docker-matrix-server-synapse-discord.service";
  dpiProxy = config.services.dpi-proxy;
  hasDpiProxy = config.services ? dpi-proxy;     # the host imports modules/system/services/dpi-proxy
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.discord = {
    image = lib.mkOption {
      type = lib.types.str;
      default = "dock.mau.dev/mautrix/discord:v0.7.7";
      description = "Container image, from mautrix's own registry (dock.mau.dev).";
    };

    proxy = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = if hasDpiProxy then dpiProxy.url else null;
      defaultText = lib.literalExpression "services.dpi-proxy.url when the dpi-proxy module is imported, else null";
      example = "socks5://172.17.0.1:1080";
      description = ''
        Proxy for every connection the bridge makes to Discord.

        The DPI proxy on this machine when it is on, which is what gets the
        bridge past a provider that blocks Discord by name. It must listen on
        an address the container can reach (Docker's bridge, 172.17.0.1, not
        127.0.0.1). null: no proxy.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.proxy == null || !(lib.hasInfix "://127." cfg.proxy || lib.hasInfix "://localhost" cfg.proxy);
        message = ''
          synapse.bridges.discord.proxy is ${toString cfg.proxy}, but the bridge
          runs in a container, where 127.0.0.1 is the container itself. Make
          the DPI proxy listen on Docker's bridge address instead:
            services.dpi-proxy.listen = "172.17.0.1";
        '';
      }
    ];

    systemd.tmpfiles.rules = [
      # No owner: the bridge makes /data its own (mautrix's uid 1337) each time it
      # starts, so an owner here was chowned back at every switch and read as a
      # drift by matrix health (as Postgres's folder, synapse/default.nix).
      "d ${cfgPath} 0777 - - -"
    ];

    virtualisation.oci-containers.containers."matrix-server-synapse-discord" = {
      image = cfg.image;
      volumes = [ "${cfgPath}:/data" ];
      # The QR login and media downloads use Go's default clients, which take
      # their proxy from HTTPS_PROXY; the logged-in session uses the bridge's
      # own `proxy` setting (set below). Discord is all https and wss, so
      # HTTP_PROXY stays unset and Synapse (http://synapse) is reached
      # directly; NO_PROXY makes sure of it.
      environment = lib.optionalAttrs (cfg.proxy != null) {
        HTTPS_PROXY = cfg.proxy;
        NO_PROXY = "synapse,localhost,127.0.0.1";
      };
      extraOptions = [ "--network=synapse-net" "--network-alias=discord" ] ++ synapse.dnsOptions;
      dependsOn = [ "matrix-server-synapse" ];
    };

    systemd.services."docker-matrix-server-synapse-discord" = lib.mkMerge [
      # The proxy on this machine, when that is what it uses. `wants`, not
      # `requires`: a restarted proxy should not restart the bridge, which
      # reconnects by itself.
      (lib.mkIf (cfg.proxy != null && hasDpiProxy) {
        after = [ "matrix-dpi-proxy.service" ];
        wants = [ "matrix-dpi-proxy.service" ];
      })
    ];

    # On first run the bridge writes its example config and exits; on the
    # second it writes registration.yaml (and the tokens into the config) and
    # exits. This fills the config in with yq, by key path, so a miss is an
    # error rather than a silent no-op. It runs before Synapse, which will not
    # start without the registration.
    systemd.services."matrix-server-synapse-discord-config" = {
      description = "Generate and configure mautrix-discord";
      wantedBy = [ "multi-user.target" ];
      before = [ "docker-matrix-server-synapse.service" containerUnit ];
      requiredBy = [ "docker-matrix-server-synapse.service" ];
      after = [ "docker.service" "docker-network-synapse-net.service" ];
      path = with pkgs; [ systemd ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -eu
        cfg="${cfgPath}/config.yaml"

        if [ ! -s "$cfg" ]; then
          echo "Generating mautrix-discord config..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" ${cfg.image} || true
        fi
        [ -s "$cfg" ] || { echo "bridge did not produce a config"; exit 1; }

        # v0.7 is the pre-bridgev2 layout: the database lives under
        # appservice. Logs go to stdout only, which the journal keeps; the
        # example's file writer would fill /data/logs as well. Idempotent:
        # safe to re-apply on every boot.
        ${pkgs.yq-go}/bin/yq -i '
          .homeserver.address = "http://synapse:8008" |
          .homeserver.domain = "${serverName}" |
          .appservice.address = "http://discord:${toString port}" |
          .appservice.hostname = "0.0.0.0" |
          .appservice.port = ${toString port} |
          .appservice.database.type = "sqlite3-fk-wal" |
          .appservice.database.uri = "file:/data/mautrix-discord.db?_txlock=immediate" |
          .bridge.permissions = {
            "${serverName}": "user",
            "@${synapse.admin.username}:${serverName}": "admin"
          } |
          .logging.min_level = "info" |
          .logging.writers = [ { "type": "stdout", "format": "pretty" } ] |
          .bridge.proxy = ${if cfg.proxy == null then "null" else builtins.toJSON cfg.proxy}
        ' "$cfg"

        # Synapse reads appservice registrations only at startup, so one that
        # appears afterwards leaves the bridge rejected with "Application
        # service has not registered this user" until Synapse restarts.
        if [ ! -s "${cfgPath}/registration.yaml" ]; then
          echo "Generating mautrix-discord registration..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" ${cfg.image} || true
          systemctl try-restart docker-matrix-server-synapse.service || true
        fi

        # Synapse runs as a different uid and has to read the registration.
        chmod a+rX "${cfgPath}" "${cfgPath}/registration.yaml" 2>/dev/null || true
      '';
    };

    # Makes the bot account (@discordbot) with the appservice token, the same
    # call the bridge makes on start. Pre-bridgev2 bridges have been seen to
    # sit retrying when the account is not there yet (mautrix-whatsapp v0.10
    # did), and this costs nothing when it is: M_USER_IN_USE.
    systemd.services."matrix-server-synapse-discord-bot" = {
      description = "Register the mautrix-discord bot account";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker-matrix-server-synapse.service" "matrix-server-synapse-discord-config.service" ];
      requires = [ "docker-matrix-server-synapse.service" ];
      path = with pkgs; [ docker coreutils gawk gnugrep systemd ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        reg="${cfgPath}/registration.yaml"
        [ -s "$reg" ] || exit 0
        as_token=$(grep -E "^as_token:" "$reg" | awk "{print \$2}" | tr -d "\"")
        [ -n "$as_token" ] || exit 0

        for _ in $(seq 1 60); do
          docker exec matrix-server-synapse \
            curl -sf http://localhost:8008/_matrix/client/versions >/dev/null 2>&1 && break
          sleep 5
        done

        docker exec matrix-server-synapse curl -s -X POST \
          -H "Authorization: Bearer $as_token" \
          -H "Content-Type: application/json" \
          -d "{\"type\":\"m.login.application_service\",\"username\":\"discordbot\"}" \
          http://localhost:8008/_matrix/client/v3/register >/dev/null 2>&1 || true

        systemctl try-restart ${containerUnit} || true
      '';
    };
  };
}
