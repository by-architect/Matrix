# linkedin — the mautrix-linkedin bridge: LinkedIn messages as Matrix rooms.
#
# How it works:
#   1. Runs the bridge in Docker, next to Synapse. Set up like signal.nix.
#   2. Before Synapse starts, a setup unit makes the bridge's config and
#      registration.yaml and fills in this server's details.
#   3. It logs in as your own LinkedIn account (puppeting), with the cookies
#      of a LinkedIn session in a browser: there is no app to pair. Each
#      conversation is a room, each person a Matrix user (linkedin_…).
#   4. Users of this server may use it; the admin account is its admin.
#   5. You link your LinkedIn by chatting with @linkedinbot (search does not
#      find bridge bots: start a chat with its full ID) and sending `login`,
#      then pasting a request copied from the browser as cURL (below).
#
# Logging in: open linkedin.com in a private window and log in. Open the
# developer tools (F12), Network tab, type "graphql" in the filter, click
# around until requests appear, right-click one: Copy, Copy as cURL. Close
# the private window (LinkedIn may end a session it sees used twice), then
# paste the copied text to @linkedinbot. The browser's user agent comes with
# it, which LinkedIn checks. The bot says when the login is done; logging out
# of that browser session ends it, and `login` again starts a new one.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/linkedin.nix ];
# Settings:    none from the vault
{ config, pkgs, lib, ... }:
let
  synapse = config.services.synapse;
  cfg = synapse.bridges.linkedin;
  cfgPath = "${synapse.dataPath}/linkedin";
  serverName = synapse.serverName;
  # The bridge's own default, so its docs and logs agree with this.
  port = 29341;
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.linkedin = {
    image = lib.mkOption {
      type = lib.types.str;
      default = "dock.mau.dev/mautrix/linkedin:v26.09";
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

    virtualisation.oci-containers.containers."matrix-server-synapse-linkedin" = {
      image = cfg.image;
      volumes = [ "${cfgPath}:/data" ];
      extraOptions = [ "--network=synapse-net" "--network-alias=linkedin" ]
        ++ synapse.dnsOptions;
      dependsOn = [ "matrix-server-synapse" ];
    };

    # On first run the bridge writes its example config and exits; on the
    # second it writes registration.yaml (and the tokens into the config) and
    # exits. This fills the config in with yq, by key path, so a miss is an
    # error rather than a silent no-op. It runs before Synapse, which will not
    # start without the registration.
    systemd.services."matrix-server-synapse-linkedin-config" = {
      description = "Generate and configure mautrix-linkedin";
      wantedBy = [ "multi-user.target" ];
      before = [ "docker-matrix-server-synapse.service" "docker-matrix-server-synapse-linkedin.service" ];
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
          echo "Generating mautrix-linkedin config..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" ${cfg.image} || true
        fi
        [ -s "$cfg" ] || { echo "bridge did not produce a config"; exit 1; }

        # bridgev2 layout: database is top level, and appservice.database must
        # not exist at all. Logs go to stdout only, which the journal keeps.
        # Idempotent: safe to re-apply on every boot, which also repairs a
        # config left half-configured by an earlier failed attempt.
        ${pkgs.yq-go}/bin/yq -i '
          del(.appservice.database) |
          .database.type = "sqlite3-fk-wal" |
          .database.uri = "file:/data/linkedin.db?_txlock=immediate" |
          .homeserver.address = "http://synapse:8008" |
          .homeserver.domain = "${serverName}" |
          .appservice.address = "http://linkedin:${toString port}" |
          .appservice.hostname = "0.0.0.0" |
          .appservice.port = ${toString port} |
          .bridge.permissions = {
            "${serverName}": "user",
            "@${synapse.admin.username}:${serverName}": "admin"
          } |
          .logging.min_level = "info" |
          .logging.writers = [ { "type": "stdout", "format": "pretty" } ]
        ' "$cfg"

        # Synapse reads appservice registrations only at startup, so one that
        # appears afterwards leaves the bridge rejected with "Application
        # service has not registered this user" until Synapse restarts.
        if [ ! -s "${cfgPath}/registration.yaml" ]; then
          echo "Generating mautrix-linkedin registration..."
          ${pkgs.docker}/bin/docker run --rm -v "${cfgPath}:/data" ${cfg.image} || true
          systemctl try-restart docker-matrix-server-synapse.service || true
        fi

        # Synapse runs as a different uid and has to read the registration.
        chmod a+rX "${cfgPath}" "${cfgPath}/registration.yaml" 2>/dev/null || true
      '';
    };
  };
}
