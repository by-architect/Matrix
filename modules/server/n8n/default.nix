# n8n — a web app for building automations ("workflows").
#
# How it works:
#   1. Runs n8n with the NixOS service (SQLite in /var/lib/n8n), on this
#      machine's Tailscale address, port 5678.
#   2. nginx passes `port` on to it, also on the Tailscale address.
#   3. Its workflows can SSH to tailnet machines (100.70.50.*) without a
#      host key check.
#
# Use it:      import it in a host: imports = [ …/modules/server/n8n ];
# Settings:    admin.username and admin.password, the login, in the host file
#              from the vault.
{ config, pkgs, lib, ... }:
let
  serverUser = config.services.n8n.admin;
in
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.n8n = {
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = ''
        This machine's Tailscale address: n8n and its nginx proxy listen there. Set it in the host
        file (from the vault).
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8003;
      description = "Host port the n8n nginx proxy listens on.";
    };

    admin = {
      username = lib.mkOption {
        type = lib.types.str;
        description = ''
          User name of n8n's login (basic auth).

          Private: set it in the host file from the vault.
        '';
      };

      password = lib.mkOption {
        type = lib.types.str;
        description = ''
          Password of n8n's login (basic auth).

          Private: set it in the host file from the vault.
        '';
      };
    };
  };

  config = {
  # n8n's build runs out of memory at Node's default heap size.
  nixpkgs.overlays = [
    (final: prev: {
      n8n = prev.n8n.overrideAttrs (oldAttrs: {
        env = (oldAttrs.env or { }) // {
          NODE_OPTIONS = "--max-old-space-size=3072";
        };
      });
    })
  ];

  services.n8n = {
    enable = true;
    environment = {
      # Database configuration - using SQLite (default location in /var/lib/n8n)
      DB_TYPE = "sqlite";

      # Network configuration - bind to Tailscale IP only
      N8N_HOST = config.services.n8n.address;
      N8N_PORT = "5678";

      # Security settings
      N8N_BASIC_AUTH_ACTIVE = "true";
      N8N_BASIC_AUTH_USER = serverUser.username;
      N8N_BASIC_AUTH_PASSWORD = serverUser.password;
      N8N_SECURE_COOKIE = "false";
      N8N_BLOCK_TIMEOUT = "600000";
      N8N_NODES_TIMEOUT = "600000";
      N8N_RUNNERS_TASK_REQUEST_TIMEOUT = "600000";
      EXECUTIONS_TIMEOUT = "600000";
      EXECUTIONS_TIMEOUT_MAX = "600000";
      N8N_DEFAULT_HTTP_REQUEST_TIMEOUT = "600000";
      N8N_HTTP_REQUEST_TIMEOUT = "600000";
      N8N_EXECUTION_TIMEOUT="600000";

      # Timezone
      GENERIC_TIMEZONE = "Europe/Istanbul";

      # Disable telemetry
      N8N_DIAGNOSTICS_ENABLED = "false";

      # User management
      N8N_USER_MANAGEMENT_DISABLED = "false";

      # Workflow settings
      WORKFLOWS_DEFAULT_NAME = "New Workflow";
    };
  };

  # Extend systemd service to include SSH and other common tools
  systemd.services.n8n = {
    path = with pkgs; [
      openssh
      bash
      coreutils
      gnugrep
      gnused
      gawk
    ];
  };

  # Create .ssh directory and config for n8n user
  systemd.tmpfiles.rules = [
    "d /var/lib/n8n/.ssh 0700 n8n n8n -"
  ];

  # Write SSH config to disable host key checking for Tailscale network
  environment.etc."n8n-ssh-config".text = ''
    Host 100.70.50.*
      StrictHostKeyChecking no
      UserKnownHostsFile /dev/null
  '';

  # Link SSH config for n8n service
  system.activationScripts.n8nSshConfig = ''
    mkdir -p /var/lib/n8n/.ssh
    ln -sf /etc/n8n-ssh-config /var/lib/n8n/.ssh/config
    chown -R n8n:n8n /var/lib/n8n/.ssh
  '';

  # Nginx reverse proxy configuration
  services.nginx.virtualHosts."n8n.local" = {
    listen = [
      { addr = config.services.n8n.address; port = config.services.n8n.port; }
    ];
    locations."/" = {
      proxyPass = "http://${config.services.n8n.address}:5678";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
      '';
    };
  };

  # Open firewall ports
  networking.firewall.allowedTCPPorts = [ 5678 config.services.n8n.port ];

  # nixpkgs names the real unit n8n. This empty unit mirrors its state under
  # a matrix-server-* name, like every other app here.
  systemd.services.matrix-server-n8n = {
    description = "Matrix alias for n8n";
    bindsTo = [ "n8n.service" ];
    after = [ "n8n.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/true";
    };
  };
  };
}
