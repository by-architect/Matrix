# ntfy — a push notification server, and the Matrix push gateway for phones.
#
# How it works:
#   1. Runs the ntfy container. Messages and attachments are kept in
#      `dataPath`, so a phone that was offline still gets them.
#   2. Matrix apps on the phone (UnifiedPush) get their pushes through it.
#   3. With `tailscaleServe` it is also on HTTPS, at port 8443 of the tailnet
#      name: Android refuses plain HTTP for this.
#   4. The phone uses it through Nixup's services.ntfy (hosts/logos), with
#      no ntfy app: Nixup is the phone's UnifiedPush distributor, so the
#      Matrix apps' push topics (up…) are here, and it listens to the
#      phone's own topic, "logos": curl -d "text" https://<this>:8443/logos
#      from any machine shows on the phone.
#
# Use it:      import it in a host: imports = [ …/modules/server/ntfy ];
# Settings:    user and baseUrl (the address the phone reaches it at), in the host file
{ config, pkgs, lib, ... }:
let
  appName = "ntfy";
  internalPort = 80;
  externalPort = 8018;
  image = "binwiederhier/ntfy:v2.28.0";
in
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.${appName} = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user ntfy's folders belong to, who may also use docker without sudo: the machine's
        main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = externalPort;
      description = "Host port ${appName}'s web UI is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/${appName}";
      description = ''
        Folder where ntfy keeps its data: the message cache and attachments.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = image;
      description = "Container image. Pinned to a version, so a restart never upgrades it.";
    };

    tailscaleServe = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Publish ntfy over HTTPS on the tailnet with `tailscale serve`.

        Needed for Matrix push to use this server. Android blocks plain HTTP,
        so the phone falls back to the public gateway, which cannot reach a
        tailnet address (Element: "Test Push loop back: timeout waiting for
        push"). Not on port 443, because Synapse already serves there.
      '';
    };

    tailscaleServePort = lib.mkOption {
      type = lib.types.port;
      default = 8443;
      description = ''
        HTTPS port for `tailscale serve`.

        Tailscale only offers HTTPS on 443, 8443 and 10000.
      '';
    };

    baseUrl = lib.mkOption {
      type = lib.types.str;
      example = "https://mjolnir.tail1234.ts.net:8443";
      description = ''
        Address the phone uses to reach this ntfy. Set it in the host file.

        https://<MagicDNS name>:<tailscaleServePort> with tailscaleServe,
        else http://<Tailscale address>:<port>. Needed for the Matrix push
        gateway: ntfy does not serve /_matrix/push/v1/notify without it, and
        it is handed to Matrix clients, so a wrong value means pushes are
        accepted and then lost.
      '';
    };

    behindProxy = lib.mkOption {
      type = lib.types.bool;
      default = config.services.ntfy.tailscaleServe;
      defaultText = lib.literalExpression "config.services.ntfy.tailscaleServe";
      description = ''
        Trust the client address a proxy passes on (X-Forwarded-For).

        Turn on behind `tailscale serve` or any proxy, or ntfy rate-limits
        all clients together as if they were one.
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
    users.users.${config.services.${appName}.user}.extraGroups = [ "docker" ];

    # Owned by the host user rather than root: systemd-tmpfiles refuses to act
    # below a directory whose owner differs from its parent ("unsafe path
    # transition"), which silently breaks every app under the shared
    # Storage/Data/AppData/server parent. Docker does not care about host-side
    # ownership.
    systemd.tmpfiles.rules = [
      "d ${config.services.${appName}.dataPath} 0777 ${config.services.${appName}.user} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers."matrix-server-${appName}" = {
        image = config.services.${appName}.image;
        ports = [ "${toString config.services.${appName}.port}:${toString internalPort}" ];
        cmd = [ "serve" ];
        volumes = [ "${config.services.${appName}.dataPath}:/data" ];
        environment = {
          # ntfy will not enable its Matrix push gateway without a base URL.
          NTFY_BASE_URL = config.services.ntfy.baseUrl;
          NTFY_LISTEN_HTTP = ":${toString internalPort}";
          # Without a cache, a notification arriving while the phone is offline
          # is discarded rather than delivered on reconnect.
          NTFY_CACHE_FILE = "/data/cache.db";
          NTFY_ATTACHMENT_CACHE_DIR = "/data/attachments";
          NTFY_BEHIND_PROXY = lib.boolToString config.services.ntfy.behindProxy;
          # No sign-up or login in the web app.
          NTFY_ENABLE_SIGNUP = "false";
          NTFY_ENABLE_LOGIN = "false";
        };
      };
    };

    systemd.services."matrix-server-ntfy-tailscale-serve" =
      lib.mkIf config.services.ntfy.tailscaleServe {
        description = "Serve ntfy over HTTPS on the tailnet";
        after = [ "tailscaled.service" "docker-matrix-server-ntfy.service" ];
        wants = [ "tailscaled.service" ];
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        # Idempotent; the certificate is fetched lazily on the first request,
        # so the very first load can take a few seconds.
        script = ''
          ${config.services.tailscale.package}/bin/tailscale serve --bg \
            --https=${toString config.services.ntfy.tailscaleServePort} \
            http://127.0.0.1:${toString config.services.ntfy.port}
        '';
      };

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.${appName}.openFirewall [ config.services.${appName}.port ];
  };
}
