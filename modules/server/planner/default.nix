# planner — turn Matrix room updates into Nextcloud events and tasks in OpenShell.
#
# Use it:      imports = [ …/modules/server/planner ];
# Settings:    linkRooms contains exact Matrix room IDs. The Nextcloud and
#              Synapse agent tools retain their own logins on the host.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.planner;
  synapse = config.services.synapse;
  bridge = synapse.bridges.postmoogle or { };
  mailLogin = bridge.login or "postmoogle";
  # OpenShell shares persistent directories only. Expose just this socket.
  socketDir = "/var/lib/matrix-planner";
  client = pkgs.writeShellScriptBin "planner" ''
    exec ${pkgs.python3}/bin/python3 -I ${./worker.py} ${./output.json} "$@"
  '';
  enabled = name: config.services.nextcloud.agentTools.tools.${name}
    && (config.services.agentTools.tools.${name} or true);
in
{
  imports = [ ../openshell ../nextcloud/agent-tools.nix ../synapse/agent-tools.nix ];

  options.services.planner = {
    linkRooms = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [ ];
      description = "Matrix room IDs whose messages and link previews the planner reads.";
    };
    calendar = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = "Main";
      description = "Nextcloud calendar for scheduled events.";
    };
    personalList = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = "Main";
      description = "Nextcloud list for exams, assignments and personal tasks.";
    };
    projectList = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = "Project";
      description = "Nextcloud list for project tasks.";
    };
    projectsFolder = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = null;
      description = "Nextcloud folder whose immediate directory names supply project tags.";
    };
    projectTags = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [ ];
      description = "Additional project names to use as tags.";
    };
    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "Seconds between checks for changes to Nextcloud tasks.";
    };
  };

  config = {
    assertions = [{
      assertion = enabled "tasks" && enabled "calendar";
      message = "The planner needs the Nextcloud tasks and calendar tools.";
    }];

    services.openshell.shells = [{
      name = "planner";
      packages = [ pkgs.codex client ];
      skills = [ ../../../matrix/shell-skills/plan-inbox ];
      command = [ "/bin/planner" ];
      paths = [ { source = socketDir; target = "/sandbox/.planner"; readOnly = true; } ];
      network = false;
    }];

    # Keep the host's logins, general tool server and project directories private.
    systemd.sockets.matrix-planner = {
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "${socketDir}/planner.sock" ];
      socketConfig = {
        SocketUser = config.services.openshell.user;
        SocketMode = "0600";
        Service = "matrix-server-agent-tools.service";
      };
    };
    systemd.services.matrix-server-agent-tools = {
      requires = [ "matrix-planner.socket" ];
      after = [ "matrix-planner.socket" ];
    };
    systemd.services.matrix-openshell-shell-planner = {
      requires = [ "matrix-planner.socket" ];
      after = [ "matrix-planner.socket" ];
    };
    services.agentTools.groups.planner = {
      module = "planner";
      files = [ ./planner.py ./planner_cloud.py ];
      tools = [ ];
      config = {
        inherit (cfg) linkRooms calendar personalList projectList projectsFolder projectTags intervalSeconds;
        mailboxes = lib.mapAttrsToList (_: a: "${a.mailbox}@${a.domain}") (bridge.fetch.accounts or { });
        mailBot = if lib.hasPrefix "@" mailLogin then mailLogin else "@${mailLogin}:${synapse.serverName}";
        smsPrefix = synapse.bridges.sms.userPrefix or null;
      };
    };
  };
}
