# wazuh — a security monitor (SIEM) for the logs of your machines.
#
# How it works:
#   1. On first start it clones Wazuh's Docker files (v4.9.2) into `dataPath`
#      and makes the certificates its parts need.
#   2. Runs the single-node stack with docker-compose; the dashboard is on
#      `port`.
#   3. Opens the agent ports (1514, 1515), the API (55000), the indexer
#      (9200) and syslog (514/udp) in the firewall.
#
# Use it:      import it in a host: imports = [ …/modules/server/wazuh ];
{ config, pkgs, lib, ... }:
{
  imports = [ ../common.nix ];   # the shared AppData/server folder

  options.services.wazuh = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user Wazuh's folders belong to, who may also use docker without sudo: the machine's
        main user.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8008;
      description = "Host port the Wazuh dashboard is published on.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/wazuh";
      description = ''
        Folder where Wazuh keeps its data.

        The cloned docker-compose files, plus the indexer and dashboard data.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open `port` and the agent/API ports in the firewall. Not used yet: they are always opened.";
    };
  };

  config = {
    virtualisation.docker.enable = true;
    users.users.${config.services.wazuh.user}.extraGroups = [ "docker" ];

    # The indexer (OpenSearch) crashes without this.
    boot.kernel.sysctl = {
      "vm.max_map_count" = 262144;
    };

    systemd.tmpfiles.rules = [
      "d ${config.services.wazuh.dataPath} 0777 ${config.services.wazuh.user} users -"
    ];

    # Using a systemd service to manage the Docker Compose stack
    systemd.services."matrix-server-wazuh" = {
      description = "Wazuh Docker Compose Stack";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker.service" "network.target" ];
      requires = [ "docker.service" ];

      path = [ pkgs.docker pkgs.docker-compose pkgs.git pkgs.bash pkgs.gnused ];

      preStart = ''
        # 1. Clone the official Wazuh docker repo into the dataPath if it doesn't exist
        if [ ! -d "${config.services.wazuh.dataPath}/wazuh-docker" ]; then
          git clone --depth 1 -b v4.9.2 https://github.com/wazuh/wazuh-docker.git ${config.services.wazuh.dataPath}/wazuh-docker
        fi

        cd ${config.services.wazuh.dataPath}/wazuh-docker/single-node

        # 2. Correct Port Replacement: Dashboard uses 5601 internally, mapped to 443 externally.
        git restore docker-compose.yml
        sed -i -E "s/443:5601/${toString config.services.wazuh.port}:5601/g" docker-compose.yml

        # 3. Generate required SSL certificates for the internal network if they don't exist
        if [ ! -d "config/wazuh_indexer_ssl_certs" ]; then
          docker-compose -f generate-indexer-certs.yml run --rm generator
        fi
      '';

      script = ''
        cd ${config.services.wazuh.dataPath}/wazuh-docker/single-node
        # Force recreate to discard the broken 443 container and build the 8007 one
        docker-compose up --force-recreate --remove-orphans
      '';

      preStop = ''
        cd ${config.services.wazuh.dataPath}/wazuh-docker/single-node
        docker-compose down
      '';

      serviceConfig = {
        Restart = "always";
        User = "root";
      };
    };

    # Open necessary firewall ports for Wazuh components
    networking.firewall = {
      allowedTCPPorts = [
        config.services.wazuh.port # Wazuh Web Dashboard
        1514         # Agent communication
        1515         # Agent enrollment
        55000        # Wazuh API
        9200         # Indexer API
      ];
      allowedUDPPorts = [
        514          # Syslog data
      ];
    };
  };
}
