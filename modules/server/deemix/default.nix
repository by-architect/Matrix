# deemix — a web app that downloads music from Deezer.
#
# How it works:
#   1. Runs the Deemix container; its web page is on `port`.
#   2. Its settings stay in `dataPath`/config; songs go to `musicPath`.
#   3. The newest image is pulled before each start (no version tags).
#
# Use it:      import it in a host: imports = [ …/modules/server/deemix ];
{ config, pkgs, lib, ... }:
{
  imports = [ ../common.nix ];   # the shared AppData/server folder

  options.services.deemix = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Deemix's folders belong to, who may also use docker without sudo: the machine's
        main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8004;
      description = "Host port Deemix's web UI is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/deemix";
      description = ''
        Folder where Deemix keeps its settings (under config/).

        Downloads go to `musicPath`, which usually points at the music
        library instead.
      '';
    };

    musicPath = lib.mkOption {
      type = lib.types.str;
      default = "${config.services.deemix.dataPath}/downloads";
      description = "Folder Deemix downloads music into.";
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "ghcr.io/bambanah/deemix:latest";
      description = ''
        Container image.

        Upstream publishes no version tags, so this one floats: it is pulled
        again before every start.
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
    users.users.${config.services.deemix.user}.extraGroups = [ "docker" ];

    systemd.tmpfiles.rules = [
      "d ${config.services.deemix.dataPath} 0777 ${config.services.deemix.user} users -"
      "d ${config.services.deemix.dataPath}/config 0777 ${config.services.deemix.user} users -"
      "d ${config.services.deemix.musicPath} 0755 ${config.services.deemix.user} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers."matrix-server-deemix" = {
        image = config.services.deemix.image;
        ports = [ "${toString config.services.deemix.port}:6595" ];
        volumes = [
          "${config.services.deemix.musicPath}:/downloads"
          "${config.services.deemix.dataPath}/config:/config"
        ];
        environment = {
          PUID = "1000";
          PGID = "100";
        };
      };
    };

    systemd.services."docker-matrix-server-deemix".preStart = lib.mkBefore ''
      ${pkgs.docker}/bin/docker pull ${config.services.deemix.image}
    '';

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.deemix.openFirewall [ config.services.deemix.port ];
  };
}
