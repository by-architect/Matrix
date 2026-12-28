# signal — the mautrix-signal bridge: Signal chats as Matrix rooms.
#
# How it works:
#   1. Runs the bridge in Docker, next to Synapse.
#   2. Before Synapse starts, a setup unit makes the bridge's config and
#      registration.yaml and fills in this server's details.
#   3. Users of this server may use it; the admin account is its admin.
#   4. You link your Signal by chatting with the bridge's bot.
#   5. Fixed DNS servers (synapse.containerDns): with the boot-time copy the
#      bridge could not look up chat.signal.org and stayed silent for days.
#   6. A watchdog restarts the bridge when it keeps failing to reach Signal.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/signal.nix ];
{ config, pkgs, lib, ... }:
let
  cfgPath = "${config.services.synapse.dataPath}/signal";
  serverName = config.services.synapse.serverName;
  cfg = config.services.synapse.bridges.signal;
  unit = "docker-matrix-server-synapse-signal.service";
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.signal = {
    image = lib.mkOption {
      type = lib.types.str;
      default = "dock.mau.dev/mautrix/signal:v26.12";
      description = ''
        Container image, from mautrix's own registry (dock.mau.dev).

        Needs v26.11 or newer: Signal's server now wants the size of a file
        before its upload, and older bridges fail to send pictures and files
        ("failed to reupload media").
      '';
    };

    watchdog = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Restart the bridge when it keeps failing to reach Signal.

        Checked every 20 minutes: 5 or more failed connections in the last
        15 minutes means the bridge is stuck (it retries at most once a
        minute, so a short network cut stays under that). A restart gives
        it a fresh network and Signal connection. It cannot fix a Signal
        login that was removed on the phone; that needs linking again.
      '';
    };
  };

  config = {
    systemd.tmpfiles.rules = [
      # No owner: the bridge makes /data its own (mautrix's uid 1337) each time it
      # starts, so an owner here was chowned back at every switch and read as a
      # drift by matrix health (as Postgres's folder, synapse/default.nix).
      "d ${cfgPath} 0777 - - -"
    ];

    virtualisation.oci-containers.containers."matrix-server-synapse-signal" = {
      image = config.services.synapse.bridges.signal.image;
      volumes = [ "${cfgPath}:/data" ];
      extraOptions = [ "--network=synapse-net" "--network-alias=signal" ]
        ++ config.services.synapse.dnsOptions;
      dependsOn = [ "matrix-server-synapse" ];
    };

    systemd.services."matrix-server-synapse-signal-config" = {
      description = "Generate and configure mautrix-signal";
      wantedBy = [ "multi-user.target" ];
      before = [ "docker-matrix-server-synapse.service" "docker-matrix-server-synapse-signal.service" ];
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
          echo "Generating mautrix-signal config..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" \
            ${config.services.synapse.bridges.signal.image} || true
        fi
        [ -s "$cfg" ] || { echo "bridge did not produce a config"; exit 1; }

        # bridgev2 layout: database is top level, and appservice.database must
        # not exist at all. del() is what repairs a config an earlier version
        # of this module corrupted by writing the key.
        ${pkgs.yq-go}/bin/yq -i '
          del(.appservice.database) |
          .database.type = "sqlite3-fk-wal" |
          .database.uri = "file:/data/signal.db?_txlock=immediate" |
          .homeserver.address = "http://synapse:8008" |
          .homeserver.domain = "${serverName}" |
          .appservice.address = "http://signal:29328" |
          .appservice.hostname = "0.0.0.0" |
          .appservice.port = 29328 |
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
          echo "Generating mautrix-signal registration..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" \
            ${config.services.synapse.bridges.signal.image} || true
          systemctl try-restart docker-matrix-server-synapse.service || true
        fi

        chmod a+rX "${cfgPath}" "${cfgPath}/registration.yaml" 2>/dev/null || true
      '';
    };

    systemd.services."matrix-server-synapse-signal-watchdog" = lib.mkIf cfg.watchdog {
      description = "Restart mautrix-signal when it cannot reach Signal";
      path = with pkgs; [ systemd gnugrep ];
      serviceConfig.Type = "oneshot";
      script = ''
        systemctl is-active --quiet ${unit} || exit 0
        # The window is shorter than the timer, so lines from before an
        # earlier restart are never counted twice.
        failed=$(journalctl -u ${unit} --since -15min --no-pager -o cat \
          | grep -c "Failed to connect, waiting to retry" || true)
        if [ "$failed" -ge 5 ]; then
          echo "mautrix-signal failed to reach Signal $failed times in 15 minutes; restarting it"
          systemctl restart ${unit}
        fi
      '';
    };

    systemd.timers."matrix-server-synapse-signal-watchdog" = lib.mkIf cfg.watchdog {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "20min";
        OnUnitActiveSec = "20min";
      };
    };
  };
}
