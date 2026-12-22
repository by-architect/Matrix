# logs — a small web endpoint that posts log lines into Matrix rooms.
#
# How it works:
#   1. A program POSTs a line to /log/<name> on `port` (8010), with `token`
#      as a Bearer token (no Matrix login needed).
#   2. The line is posted in the room "Log: <name>", made the first time.
#   3. It posts as a normal Matrix user (logbot), made on first start.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/logs.nix ];
# Settings:    in the host file, from the vault: token and password
{ config, pkgs, lib, ... }:
let
  cfg = config.services.synapse.bridges.logs;
  statePath = "${config.services.synapse.dataPath}/logs";
  serverName = config.services.synapse.serverName;

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  bridgeSrc = pkgs.runCommand "logs-bridge-src" { } ''
    mkdir -p $out
    cp ${import ./logs-bridge-script.nix { inherit pkgs; }} $out/bridge.py
    cp ${import ./matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
  '';

  bridgeConfig = pkgs.writeText "logs-bridge.json" (builtins.toJSON {
    statePath = "${statePath}/state.db";
    homeserver = "http://127.0.0.1:${toString config.services.synapse.port}";
    login = cfg.login;
    password = cfg.password;
    token = cfg.token;
    owners = map (u: "@${u}:${serverName}") cfg.owners;
    bind = cfg.bind;
    inherit (cfg) port roomPrefix msgtype maxMessageChars maxBodyBytes;
  });
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.logs = {
    isAppservice = lib.mkOption {
      type = lib.types.bool;
      default = false;
      internal = true;
      readOnly = true;
      description = ''
        Always false: this bridge is not an appservice.

        It writes no registration.yaml, and Synapse will not start if it is
        pointed at a missing file.
      '';
    };

    login = lib.mkOption {
      type = lib.types.str;
      default = "logbot";
      description = "Matrix user name the service posts as.";
    };

    password = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password of the service's Matrix user (`login`), made with it on first start.

        The build stops while it is empty. Private: set it in the host file
        from the vault.
      '';
    };

    token = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Bearer token a program sends with each log line.

        The only thing between this endpoint and anyone who can reach the
        port, so the build stops while it is empty. Private: set it in the
        host file from the vault.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8010;
      description = "Port the HTTP endpoint listens on.";
    };

    bind = lib.mkOption {
      type = lib.types.str;
      default = "0.0.0.0";
      description = ''
        Address to listen on.

        All network cards by default, so other machines can send logs; the
        firewall and the token limit who can. Use 127.0.0.1 to allow this
        machine only.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` in the firewall.";
    };

    roomPrefix = lib.mkOption {
      type = lib.types.str;
      default = "Log: ";
      description = ''
        Text in front of every room name.

        Posting to `/log/backups` makes the room "Log: backups".
      '';
    };

    msgtype = lib.mkOption {
      type = lib.types.enum [ "m.notice" "m.text" ];
      default = "m.notice";
      description = ''
        Matrix message type for log lines.

        The default, m.notice, marks them as coming from a program, so
        clients do not notify for each line. Use m.text to notify like a
        normal message.
      '';
    };

    maxMessageChars = lib.mkOption {
      type = lib.types.ints.positive;
      default = 16000;
      description = ''
        Longest log line, in characters.

        Longer lines are cut, with a marker. Synapse refuses messages over
        64 KiB, which would lose the line completely.
      '';
    };

    maxBodyBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1048576;
      description = "Largest request accepted, in bytes. Bigger ones are refused.";
    };

    owners = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ config.services.synapse.admin.username ];
      defaultText = lib.literalExpression "[ the admin user ]";
      description = ''
        Matrix users invited to each log room, as admins.

        User names without @ or :server. The service makes the room and
        would otherwise be its only admin.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.token != "";
        message = ''
          synapse.bridges.logs is imported but its token (bridges.logs.token)
          is empty. That token is the only thing standing between this
          endpoint and anyone who can reach the port, so it is required
          rather than optional.
        '';
      }
      {
        assertion = cfg.password != "";
        message = ''
          synapse.bridges.logs is imported but its password
          (bridges.logs.password) is empty. The service logs in as a normal
          Matrix account.
        '';
      }
    ];

    systemd.tmpfiles.rules = [
      "d ${statePath} 0750 ${config.services.synapse.user} users -"
    ];

    networking.firewall.allowedTCPPorts = lib.optionals cfg.openFirewall [ cfg.port ];

    systemd.services."matrix-server-synapse-logs" = {
      description = "HTTP log endpoint for Matrix";
      wantedBy = [ "multi-user.target" ];
      after = [
        "docker-matrix-server-synapse.service"
        "matrix-server-synapse-logs-user.service"
      ];

      serviceConfig = {
        User = config.services.synapse.user;
        Group = "users";
        ExecStart = "${python}/bin/python3 ${bridgeSrc}/bridge.py --config ${bridgeConfig}";
        Restart = "always";
        RestartSec = "120s";
      };
    };

    systemd.services."matrix-server-synapse-logs-user" = {
      description = "Create the log endpoint's Matrix account";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker-matrix-server-synapse.service" ];
      requires = [ "docker-matrix-server-synapse.service" ];
      before = [ "matrix-server-synapse-logs.service" ];
      path = with pkgs; [ docker coreutils ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        for _ in $(seq 1 60); do
          docker exec matrix-server-synapse \
            curl -sf http://localhost:8008/_matrix/client/versions >/dev/null 2>&1 && break
          sleep 5
        done

        docker exec matrix-server-synapse register_new_matrix_user \
          -c /config/homeserver.yaml \
          -u ${lib.escapeShellArg cfg.login} \
          -p ${lib.escapeShellArg cfg.password} \
          --no-admin http://localhost:8008 2>&1 | grep -v "User ID already taken" || true
      '';
    };
  };
}
