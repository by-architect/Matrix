# superproductivity — a to-do list and time tracker in the browser.
#
# How it works:
#   1. Runs the Super Productivity container; its web page is on `port`.
#   2. `dataPath` is mounted into the container as /data.
#
# Use it:      import it in a host: imports = [ …/modules/server/superproductivity ];
{ config, pkgs, lib, ... }:
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.superproductivity = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Super Productivity's folders belong to, who may also use docker without sudo: the
        machine's main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8018;
      description = "Host port Super Productivity's web UI is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/superproductivity";
      description = ''
        Folder mounted into the Super Productivity container as /data.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "johannesjo/super-productivity:latest";
      description = "Container image. It is :latest, and Docker keeps the copy it pulled first.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` in the firewall.";
    };
  };

  config = {
    virtualisation.docker.enable = true;
    users.users.${config.services.superproductivity.user}.extraGroups = [ "docker" ];

    # Owned by the host user rather than root: systemd-tmpfiles refuses to act
    # below a directory whose owner differs from its parent ("unsafe path
    # transition"), which silently breaks every app under the shared
    # Storage/Data/AppData/server parent. Docker does not care about host-side
    # ownership.
    systemd.tmpfiles.rules = [
      "d ${config.services.superproductivity.dataPath} 0777 ${config.services.superproductivity.user} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers."matrix-server-superproductivity" = {
        image = config.services.superproductivity.image;
        ports = [ "${toString config.services.superproductivity.port}:80" ];
        volumes = [ "${config.services.superproductivity.dataPath}:/data" ];
        environment = {
        };
      };
    };

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.superproductivity.openFirewall [ config.services.superproductivity.port ];
  };
}
