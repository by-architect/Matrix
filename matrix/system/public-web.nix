# Shared by the assistant and config shells. The unrestricted project
# proxy can also reach private services, including the host's ADB server.
{ lib, pkgs, ... }:
let
  host = "host.openshell.internal";
  webPort = 3130;
  webConfig = pkgs.writeText "matrix-public-web.json" (builtins.toJSON {
    log.level = "warn";
    inbounds = [ { type = "http"; listen = "127.0.0.1"; listen_port = webPort; } ];
    dns.servers = [ { type = "local"; tag = "local"; } ];
    route.rules = [
      { port = [ 80 443 ]; invert = true; action = "reject"; }
      { action = "resolve"; }
      { ip_is_private = true; action = "reject"; }
      { ip_cidr = [ "100.64.0.0/10" "169.254.0.0/16" "fe80::/10" ]; action = "reject"; }
    ];
    outbounds = [ { type = "direct"; } ];
  });
in
{
  lib.matrixPublicWeb = {
    port = webPort;
    proxy = "http://${host}:${toString webPort}";
    unit = "matrix-public-web.service";
    connection = binary: { inherit binary host; port = webPort; };
  };
  systemd.services.matrix-public-web = {
    description = "Public web access for Matrix shells";
    serviceConfig = {
      ExecStart = "${lib.getExe pkgs.sing-box} run -c ${webConfig}";
      DynamicUser = true;
      Restart = "on-failure";
    };
  };
}
