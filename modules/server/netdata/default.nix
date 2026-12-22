# netdata — live charts of this machine: CPU, memory, disks, containers.
#
# How it works:
#   1. Runs the Netdata container with the host's network and processes, and
#      read-only views of /, /proc, /sys and the Docker socket.
#   2. Its dashboard is at http://<this machine>:19999 (set in netdata.conf).
#   3. Config, state and metrics are kept in `dataPath`.
#
# Use it:      import it in a host: imports = [ …/modules/server/netdata ];
{ config, pkgs, lib, ... }:
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.netdata = {
    owner = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Netdata's folders belong to, who may also use docker without sudo: the machine's
        main user. (`user` is NixOS's own option: the user its own Netdata service runs as.)
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 19999;
      description = ''
        Port of the Netdata dashboard, for the firewall rule.

        The container uses the host's network, so Netdata listens on the port
        set in its own netdata.conf. Changing this option only moves the
        firewall rule.
      '';
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/netdata";
      description = ''
        Folder where Netdata keeps its data.

        Editable config under config/, registry and health state under lib/,
        and the metrics database under cache/.
      '';
    };

    image = lib.mkOption {
      type = lib.types.str;
      default = "netdata/netdata:v2.11.0";
      description = ''
        Container image.

        Pinned rather than :stable, so a restart never upgrades it by itself.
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
    users.users.${config.services.netdata.owner}.extraGroups = [ "docker" ];

    systemd.tmpfiles.rules = [
      "d ${config.services.netdata.dataPath} 0777 ${config.services.netdata.owner} users -"
      # Upstream mounts $(pwd)/netdataconfig/netdata; this is the writable
      # config tree the agent populates with editable stock files on first run.
      "d ${config.services.netdata.dataPath}/config 0777 ${config.services.netdata.owner} users -"
      # Upstream uses the named volumes netdatalib and netdatacache. Bind
      # mounts instead, so the data lands under Storage/Data/AppData/server
      # with everything else rather than in /var/lib/docker/volumes.
      "d ${config.services.netdata.dataPath}/lib 0777 ${config.services.netdata.owner} users -"
      "d ${config.services.netdata.dataPath}/cache 0777 ${config.services.netdata.owner} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers."matrix-server-netdata" = {
        image = config.services.netdata.image;

        volumes = [
          "${config.services.netdata.dataPath}/config:/etc/netdata"
          "${config.services.netdata.dataPath}/lib:/var/lib/netdata"
          "${config.services.netdata.dataPath}/cache:/var/cache/netdata"

          # Read-only views of the host that the collectors read metrics from.
          # rslave propagation means mounts appearing on the host later (a USB
          # disk, another container's overlay) become visible inside without a
          # restart; without it Netdata reports stale filesystem data.
          "/:/host/root:ro,rslave"
          "/etc/passwd:/host/etc/passwd:ro"
          "/etc/group:/host/etc/group:ro"
          "/etc/localtime:/etc/localtime:ro"
          "/proc:/host/proc:ro"
          "/sys:/host/sys:ro"
          "/etc/os-release:/host/etc/os-release:ro"
          "/var/log:/host/var/log:ro"
          "/var/run/docker.sock:/var/run/docker.sock:ro"
        ];

        # --cap-add SYS_PTRACE (read other processes' /proc) and SYS_ADMIN
        # (required by the eBPF and cgroup collectors).
        capabilities = {
          SYS_PTRACE = true;
          SYS_ADMIN = true;
        };

        extraOptions = [
          # Host networking, per upstream: Netdata reports the host's real
          # interfaces and connections rather than a bridge endpoint's. It also
          # means there is no -p mapping — the dashboard is on `port` directly.
          "--network=host"
          # Host PID namespace, so process-level collectors see real processes
          # instead of just PID 1 in the container.
          "--pid=host"
          "--security-opt=apparmor=unconfined"
        ];
      };
    };

    # Upstream's `--restart unless-stopped` is systemd's job here, not docker's.
    systemd.services."docker-matrix-server-netdata".serviceConfig = {
      Restart = lib.mkOverride 90 "always";
      RestartSec = 10;
    };

    networking.firewall.allowedTCPPorts =
      lib.optionals config.services.netdata.openFirewall [ config.services.netdata.port ];
  };
}
