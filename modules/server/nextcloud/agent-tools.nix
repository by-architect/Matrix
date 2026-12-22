# nextcloud agent-tools — Nextcloud as tools for the agent.
#
# How it works:
#   1. Adds the Nextcloud group to the agent tool server (agent-tools):
#        calendar      list, add, change (or move), remove events, with
#                      alarms; the calendars
#        tasks         list open tasks, add (tagged), tick off, change,
#                      remove; the tags in use
#        contacts      find, add, remove
#        cloud_files   list, read (any file: PDF, Office, pictures,
#                      recordings), write, move, delete, share files
#        cloud_search  Nextcloud's own search: files, events, notes, …
#        cloud_api     any other OCS or DAV call
#   2. They act as one Nextcloud account (`account`), and ask Nextcloud to
#      filter (a date range, a title word, open tasks only) instead of
#      fetching everything, which is what made the old assistant time out.
#   3. A new event goes to `defaultCalendar` (Reminders) and a new task to
#      `defaultTaskList` (Main) unless another is named; each is made the
#      first time it is missing. A task gets the tag in use that fits it.
#   4. Each tool has its own switch under `tools`.
#
# Use it:      import it in a host: imports = [ …/modules/server/nextcloud/agent-tools.nix ];
#              (it brings Nextcloud and the agent tool server with it)
# Settings:    account, and its password (from the vault), in the host file;
#              an app password made in Nextcloud's security settings is better.
{ config, lib, ... }:

let
  cfg = config.services.nextcloud.agentTools;
  shellTasks = cfg.shellTasksUser != null && cfg.tools.tasks && (config.services.agentTools.tools.tasks or true);

  toolNames = [ "calendar" "tasks" "contacts" "cloud_files" "cloud_search" "cloud_api" ];
in
{
  imports = [ ./. ../agent-tools ];   # what it plugs into

  options.services.nextcloud.agentTools = {
    account = lib.mkOption {
      type = lib.types.str;
      default = "admin";
      example = "sampleuser";
      description = ''
        Nextcloud user the tools act as.

        Its calendars, tasks and files are what the agent sees and changes,
        so use the account that owns them, not an admin who can reach them.
      '';
    };

    username = lib.mkOption {
      type = lib.types.str;
      default = cfg.account;
      defaultText = lib.literalExpression "config.services.nextcloud.agentTools.account";
      description = ''
        Name the tools log in to Nextcloud with; `account` when not set.

        The evening-before reminders (assistant/reminders.nix) log in with it
        too. Private: set it in the host file from the vault.
      '';
    };

    password = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password the tools log in to Nextcloud with: `account`'s, or an app password of it.

        The evening-before reminders (assistant/reminders.nix) log in with it
        too. Private: set it in the host file from the vault.
      '';
    };

    url = lib.mkOption {
      type = lib.types.str;
      default = "http://${config.services.nextcloud.address}:${toString config.services.nextcloud.port}";
      defaultText = lib.literalExpression ''"http://''${config.services.nextcloud.address}:''${config.services.nextcloud.port}"'';
      description = ''
        Root URL of the Nextcloud to act on (no /remote.php).

        The Tailscale address, not 127.0.0.1: Nextcloud only answers its
        trusted domains, and 127.0.0.1 is not one. A loopback URL gets the
        "untrusted domain" page with status 200, not an error.
      '';
    };

    defaultCalendar = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "Reminders";
      example = "Personal";
      description = ''
        Calendar a new event goes to when the user names none.

        Made in `account` the first time an event is added and it is missing.
        The evening-before reminders (assistant/reminders.nix) read it by
        default. Null: the first calendar that can be written to.
      '';
    };

    defaultTaskList = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "Main";
      example = "Tasks";
      description = ''
        Task list a new task goes to when the user names none.

        Made in `account` the first time a task is added and it is missing.
        Null: the first task list that can be written to.
      '';
    };

    shellTasksUser = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = null;
      description = ''
        Local user allowed to forward the private task socket to OpenShell.
        It can list, add, edit and complete tasks in this account's lists.
        Null or switching off the tasks tool disables the socket.
      '';
    };

    tools = lib.genAttrs toolNames (name: lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Offer the ${name} tool.";
    });
  };

  config = {
    assertions = [
      {
        assertion = cfg.password != "";
        message = ''
          services.nextcloud.agentTools.account is "${cfg.account}", but
          services.nextcloud.agentTools.password is empty: set its password
          in the host file from the vault.
        '';
      }
    ];

    systemd.sockets.matrix-nextcloud-tasks = lib.mkIf shellTasks {
      wantedBy = [ "sockets.target" ];
      # OpenShell can share this directory. Preserve the laptop's SSH path.
      listenStreams = [ "/var/lib/matrix-nextcloud-tasks/tasks.sock" ];
      socketConfig = {
        Symlinks = "/run/matrix-nextcloud-tasks.sock";
        RemoveOnStop = true;
        SocketUser = cfg.shellTasksUser;
        SocketMode = "0600";
        Service = "matrix-server-agent-tools.service";
      };
    };
    systemd.services.matrix-server-agent-tools = lib.mkIf shellTasks {
      requires = [ "matrix-nextcloud-tasks.socket" ];
      after = [ "matrix-nextcloud-tasks.socket" ];
    };

    services.agentTools.groups.nextcloud = {
      module = "tools_nextcloud";
      files = [ ./tools_nextcloud.py ./nextcloud_api.py ];
      tools = lib.filter (name: cfg.tools.${name}) toolNames;
      config = {
        inherit shellTasks;
        inherit (cfg) url defaultCalendar defaultTaskList;
        user = cfg.username;
        password = cfg.password;
      };
    };
  };
}
