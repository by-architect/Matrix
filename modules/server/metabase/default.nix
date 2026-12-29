# metabase — a web app for charts and dashboards over your databases.
#
# How it works:
#   1. Runs the Metabase container; its web page is on `port`.
#   2. `dataPath` is mounted into the container as /data.
#
# Use it:      import it in a host: imports = [ …/modules/server/metabase ];
{ config, pkgs, lib, ... }:
let
  serviceName = "matrix-server-metabase";
in
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.metabase = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Metabase's folders belong to, who may also use docker without sudo: the machine's
        main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8015;
      description = "Host port Metabase's web UI is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/metabase";
      description = ''
        Folder mounted into the Metabase container as /data.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "metabase/metabase:latest";
      description = "Container image. It is :latest, and Docker keeps the copy it pulled first.";
    };

  };

  config = {
    # openFirewall is NixOS's own option (it has a metabase module too, left off):
    # this one runs in Docker, with the port open unless the host says no.
    services.metabase.openFirewall = lib.mkDefault true;

    virtualisation.docker.enable = true;
    users.users.${config.services.metabase.user}.extraGroups = [ "docker" ];

    # Owned by the host user rather than root: systemd-tmpfiles refuses to act
    # below a directory whose owner differs from its parent ("unsafe path
    # transition"), which silently breaks every app under the shared
    # Storage/Data/AppData/server parent. Docker does not care about host-side
    # ownership.
    systemd.tmpfiles.rules = [
      "d ${config.services.metabase.dataPath} 0777 ${config.services.metabase.user} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers.${serviceName} = {
        image = config.services.metabase.image;
        ports = [ "${toString config.services.metabase.port}:3000" ];
        volumes = [ "${config.services.metabase.dataPath}:/data" ];
      };
    };

    systemd.services."docker-${serviceName}".serviceConfig.ExecStartPre =
      import ../docker-network-pre-start.nix { inherit config pkgs lib serviceName; };

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.metabase.openFirewall [ config.services.metabase.port ];
  };
}
