# Keep the existing tailnet origin (including T3's WebSockets and cookies).
# Only the authenticated project picker route runs on the host.
{ pkgs, config, projectShell, gateway }:
let
  cfg = config.services.t3code;
  os = config.services.openshell;
  user = os.user;
  uid = toString config.users.users.${user}.uid;
  port = toString cfg.port;
  runtime = "matrix-t3-projects";
  settings = pkgs.writeText "project-portal.json" (builtins.toJSON {
    inherit (cfg) projectHosts port;
    domain = builtins.concatStringsSep "." (builtins.tail (pkgs.lib.splitString "." os.dnsName));
    origins = map (host: "http://${host}:${port}") [ gateway os.dnsName cfg.address ];
  });
  caddy = pkgs.writeText "Caddyfile" ''
    {
      admin off
      auto_https off
    }
    :${port} {
      bind ${cfg.address}
      handle /matrix-shells {
        reverse_proxy unix//run/${runtime}/projects.sock
      }
      handle {
        reverse_proxy 127.0.0.1:${port}
      }
    }
  '';
in {
  matrix-t3-projects = {
    description = "List and start project shells for the shared T3 web app";
    wantedBy = [ "multi-user.target" ];
    after = [ "matrix-server-t3code-forward.service" "user@${uid}.service" ];
    wants = [ "user@${uid}.service" ];
    path = [ projectShell pkgs.android-tools ];
    environment = {
      HOME = config.users.users.${user}.home;
      XDG_RUNTIME_DIR = "/run/user/${uid}";
    };
    serviceConfig = {
      User = user;
      RuntimeDirectory = runtime;
      RuntimeDirectoryMode = "0700";
      WorkingDirectory = "/run/${runtime}";
      ExecStart = "${pkgs.python3}/bin/python3 ${./project_portal.py} ${settings}";
      Restart = "on-failure";
    };
  };
  matrix-t3-web = {
    description = "Shared T3 web page on the tailnet";
    wantedBy = [ "multi-user.target" ];
    after = [ "tailscaled.service" "matrix-server-t3code-forward.service" ];
    startLimitIntervalSec = 0;
    serviceConfig = {
      User = user;
      ExecStart = "${pkgs.caddy}/bin/caddy run --adapter caddyfile --config ${caddy}";
      Restart = "always";
      RestartSec = "5s";
      NoNewPrivileges = true;
      PrivateTmp = true;
    };
  };
}
