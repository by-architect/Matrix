# gmessages — the mautrix-gmessages bridge: SMS/RCS from Google Messages.
#
# How it works:
#   1. Runs the bridge in Docker, next to Synapse. Set up like signal.nix.
#   2. It pairs with Google Messages on an Android phone. The phone sends the
#      texts, so it must stay online.
#   3. Users of this server may use it; the admin account is its admin.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/gmessages.nix ];
{ config, pkgs, lib, ... }:
let
  cfgPath = "${config.services.synapse.dataPath}/gmessages";
  serverName = config.services.synapse.serverName;
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.gmessages = {
    image = lib.mkOption {
      type = lib.types.str;
      default = "dock.mau.dev/mautrix/gmessages:v26.08";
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

    virtualisation.oci-containers.containers."matrix-server-synapse-gmessages" = {
      image = config.services.synapse.bridges.gmessages.image;
      volumes = [ "${cfgPath}:/data" ];
      extraOptions = [ "--network=synapse-net" "--network-alias=gmessages" ]
        ++ config.services.synapse.dnsOptions;
      dependsOn = [ "matrix-server-synapse" ];
    };

    systemd.services."matrix-server-synapse-gmessages-config" = {
      description = "Generate and configure mautrix-gmessages";
      wantedBy = [ "multi-user.target" ];
      before = [ "docker-matrix-server-synapse.service" "docker-matrix-server-synapse-gmessages.service" ];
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
          echo "Generating mautrix-gmessages config..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" \
            ${config.services.synapse.bridges.gmessages.image} || true
        fi
        [ -s "$cfg" ] || { echo "bridge did not produce a config"; exit 1; }

        # bridgev2 layout: database is top level, and appservice.database must
        # not exist at all. del() is what repairs a config an earlier version
        # of this module corrupted by writing the key.
        ${pkgs.yq-go}/bin/yq -i '
          del(.appservice.database) |
          .database.type = "sqlite3-fk-wal" |
          .database.uri = "file:/data/gmessages.db?_txlock=immediate" |
          .homeserver.address = "http://synapse:8008" |
          .homeserver.domain = "${serverName}" |
          .appservice.address = "http://gmessages:29336" |
          .appservice.hostname = "0.0.0.0" |
          .appservice.port = 29336 |
          .bridge.permissions = {
            "${serverName}": "user",
            "@${config.services.synapse.admin.username}:${serverName}": "admin"
          }
        ' "$cfg"

        # Synapse reads appservice registrations only at startup, so a
        # registration that appears afterwards leaves the bridge rejected with
        # "Application service has not registered this user" until Synapse is
        # restarted. Generate it first, then nudge Synapse if it was missing.
        if [ ! -s "${cfgPath}/registration.yaml" ]; then
          echo "Generating mautrix-gmessages registration..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" \
            ${config.services.synapse.bridges.gmessages.image} || true
          systemctl try-restart docker-matrix-server-synapse.service || true
        fi

        chmod a+rX "${cfgPath}" "${cfgPath}/registration.yaml" 2>/dev/null || true
      '';
    };
  };
}
