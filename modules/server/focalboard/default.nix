# focalboard — a web board for projects: cards in columns, like Trello.
#
# How it works:
#   1. Runs the Focalboard container; its web page is on `port`.
#   2. Boards, cards and files live in a SQLite database in `dataPath`.
#   3. The newest image is pulled before each start (no version tags).
#
# Use it:      import it in a host: imports = [ …/modules/server/focalboard ];
{ config, pkgs, lib, ... }:
{
  imports = [ ../common.nix ];   # the shared AppData/server folder

  options.services.focalboard = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Focalboard's folders belong to, who may also use docker without sudo: the
        machine's main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8007;
      description = "Host port Focalboard's web UI is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/focalboard";
      description = ''
        Folder where Focalboard keeps its data.

        A SQLite database with every board, card and attachment.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "mattermost/focalboard:latest";
      description = ''
        Container image.

        Upstream archived the standalone server and has no version tags, so
        this one floats: it is pulled again before every start.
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
    users.users.${config.services.focalboard.user}.extraGroups = [ "docker" ];

    systemd.tmpfiles.rules = [
      "d ${config.services.focalboard.dataPath} 0777 ${config.services.focalboard.user} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers."matrix-server-focalboard" = {
        image = config.services.focalboard.image;
        ports = [ "${toString config.services.focalboard.port}:8000" ];
        volumes = [
          "${config.services.focalboard.dataPath}:/opt/focalboard/data"
        ];
      };
    };

    systemd.services."docker-matrix-server-focalboard".preStart = lib.mkBefore ''
      ${pkgs.docker}/bin/docker pull ${config.services.focalboard.image}
    '';

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.focalboard.openFirewall [ config.services.focalboard.port ];
  };
}
