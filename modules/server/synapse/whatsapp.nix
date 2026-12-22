# whatsapp — the mautrix-whatsapp bridge: WhatsApp chats as Matrix rooms.
#
# How it works:
#   1. Runs the bridge in Docker, next to Synapse.
#   2. Before Synapse starts, a setup unit makes the bridge's config and
#      registration.yaml and fills in this server's details.
#   3. Users of this server may use it; the admin account is its admin.
#   4. You link your WhatsApp by chatting with the bridge's bot.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/whatsapp.nix ];
{ config, pkgs, lib, ... }:
let
  cfgPath = "${config.services.synapse.dataPath}/whatsapp";
  serverName = config.services.synapse.serverName;
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.whatsapp = {
    image = lib.mkOption {
      type = lib.types.str;
      default = "dock.mau.dev/mautrix/whatsapp:v26.08";
      description = "Container image, from mautrix's own registry (dock.mau.dev).";
    };
  };

  config = {
    systemd.tmpfiles.rules = [
      # No owner: the bridge makes /data its own (mautrix's uid 1337) each time it
      # starts, so an owner here was chowned back at every switch and read as a
      # drift by matrix health (as Postgres's folder, synapse/default.nix).
      "d ${cfgPath} 0777 - - -"
    ];

    virtualisation.oci-containers.containers."matrix-server-synapse-whatsapp" = {
      image = config.services.synapse.bridges.whatsapp.image;
      volumes = [ "${cfgPath}:/data" ];
      extraOptions = [ "--network=synapse-net" "--network-alias=whatsapp" ]
        ++ config.services.synapse.dnsOptions;
      dependsOn = [ "matrix-server-synapse" ];
    };

    # On first run the bridge writes a config full of placeholders and exits.
    # This fills them in with yq (by key path, so a miss is an error, not a
    # silent no-op, as with sed) and makes registration.yaml. It runs before
    # Synapse, which will not start without that file.
    systemd.services."matrix-server-synapse-whatsapp-config" = {
      description = "Generate and configure mautrix-whatsapp";
      wantedBy = [ "multi-user.target" ];
      before = [ "docker-matrix-server-synapse.service" "docker-matrix-server-synapse-whatsapp.service" ];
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

        # v0.10 was the pre-bridgev2 generation and its config has a top-level
        # `whatsapp:` section but no `network:`. v26 rejects that outright
        # ("Legacy bridge config detected"), so retire it and start clean. The
        # registration is discarded with it: its tokens live in the config.
        if [ -s "$cfg" ] && ! ${pkgs.gnugrep}/bin/grep -q "^network:" "$cfg"; then
          echo "Legacy mautrix-whatsapp config found; retiring it for regeneration."
          stamp=$(date +%s)
          mv "$cfg" "$cfg.legacy-$stamp"
          rm -f "${cfgPath}/registration.yaml"
          # The pre-megabridge SQLite schema cannot be migrated by v26 — it
          # aborts with "the database appears to be on a very old
          # pre-megabridge schema". Retire it with the config; a legacy bridge
          # that was never successfully logged in has nothing worth keeping,
          # and it is renamed rather than deleted.
          for db in "${cfgPath}"/whatsapp.db*; do
            [ -e "$db" ] && mv "$db" "$db.legacy-$stamp"
          done
        fi

        if [ ! -s "$cfg" ]; then
          echo "Generating mautrix-whatsapp config..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" \
            ${config.services.synapse.bridges.whatsapp.image} || true
        fi
        [ -s "$cfg" ] || { echo "bridge did not produce a config"; exit 1; }

        # Idempotent: safe to re-apply on every boot, which also repairs a
        # config left half-configured by an earlier failed attempt.
        ${pkgs.yq-go}/bin/yq -i '
          del(.appservice.database) |
          .database.type = "sqlite3-fk-wal" |
          .database.uri = "file:/data/whatsapp.db?_txlock=immediate" |
          .homeserver.address = "http://synapse:8008" |
          .homeserver.domain = "${serverName}" |
          .appservice.address = "http://whatsapp:29318" |
          .appservice.hostname = "0.0.0.0" |
          .appservice.port = 29318 |
          .bridge.permissions = {
            "${serverName}": "user",
            "@${config.services.synapse.admin.username}:${serverName}": "admin"
          }
        ' "$cfg"

        # registration.yaml carries the as_token/hs_token pair Synapse
        # authenticates the bridge with, and its url must match
        # appservice.address above. Regenerate it whenever it is missing.
        # Synapse reads appservice registrations only at startup, so one that
        # appears afterwards leaves the bridge rejected with "Application
        # service has not registered this user" until Synapse restarts.
        if [ ! -s "${cfgPath}/registration.yaml" ]; then
          echo "Generating mautrix-whatsapp registration..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" \
            ${config.services.synapse.bridges.whatsapp.image} || true
          systemctl try-restart docker-matrix-server-synapse.service || true
        fi

        # Synapse runs as a different uid and has to read the registration.
        chmod a+rX "${cfgPath}" "${cfgPath}/registration.yaml" 2>/dev/null || true
      '';
    };

    # Makes the bot account (@whatsappbot) with the appservice token, the same
    # call the bridge makes. Written for the old v0.10 bridge, which could not
    # do it itself; bridgev2 versions (v26+) register their bot on their own.
    systemd.services."matrix-server-synapse-whatsapp-bot" = {
      description = "Register the mautrix-whatsapp bot account";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker-matrix-server-synapse.service" "matrix-server-synapse-whatsapp-config.service" ];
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

        # Returns M_USER_IN_USE once the bot exists, which is the normal case
        # on every boot after the first.
        docker exec matrix-server-synapse curl -s -X POST \
          -H "Authorization: Bearer $as_token" \
          -H "Content-Type: application/json" \
          -d "{\"type\":\"m.login.application_service\",\"username\":\"whatsappbot\"}" \
          http://localhost:8008/_matrix/client/v3/register >/dev/null 2>&1 || true

        # The bridge has been retrying every 10s meanwhile; restart it so it
        # picks the account up immediately instead of on the next retry.
        systemctl try-restart docker-matrix-server-synapse-whatsapp.service || true
      '';
    };
  };
}
