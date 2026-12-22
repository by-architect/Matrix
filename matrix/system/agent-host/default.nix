# agent-host — what the agent tools may do on this machine, over SSH.
#
# How it works:
#   1. Installs matrix-agent-host (matrix_agent_host.py): a fixed list of
#      actions — status (battery, network, logins, …), files, power, USB
#      drives, conversions, projects, logs, backups, music — each one
#      switched on or off under `actions`. It runs as the main user.
#   2. Lets the agent's own SSH key in (the vault's matrix-ssh-agent item) with
#      restrict,from="<the machine the agent runs on>",command="<that program>":
#      the key opens no shell, forwards nothing, and runs nothing else. What
#      it sends is a request the program checks against its own list.
#   3. A polkit rule lets the main user suspend, power off, lock and mount
#      USB drives without a desktop session, which is how an SSH login looks
#      to polkit. Only the actions switched on get their rule.
#   4. File contents matching `denyRead` (keys, secrets) are never read out.
#   5. The phone gets the same program as a Termux script, termux-agent.sh,
#      which scripts/logos-setup.sh installs there.
#
# Use it:      import it in a host: imports = [ …/matrix/system/agent-host ];
# Settings:    the key pair: the vault's matrix-ssh-agent item (its pub and host;
#              the agent tools hold its private half); try it by hand: matrix-agent-host info '{"what":"summary"}'
{ config, pkgs, lib, ... }:

let
  cfg = config.services.agent-host;
  # The main user, from this machine's vault note matrix-host-<name>.
  userConfig = { userName = net.self.user; homeDirectory = net.self.home; };
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;   # every machine's address; net.self is this one
  # The agent's key, the vault's matrix-ssh-agent item (matrix/helpers/vault.nix): its public half and the
  # machine it runs on, nothing secret.
  agentKey = (import ../../helpers/vault.nix { }).items."matrix-ssh-agent" or null;
  agentPub = if agentKey == null then "" else agentKey.pub or "";
  agentHost = if agentKey == null then "" else agentKey.host or "";

  # Where the key may come from: the agent's machine over the tailnet, when it
  # may reach this one (matrix.machine.access in its host file), and on that machine
  # itself, 127.0.0.1 (the agent reaches its own host that way).
  fromAddresses = lib.optional (net.hosts ? ${agentHost} && (agentHost == config.networking.hostName || net.reachedBy ? ${agentHost}))
      net.hosts.${agentHost}.ip
    ++ lib.optional (agentHost == config.networking.hostName) "127.0.0.1";

  enabledActions = lib.attrNames (lib.filterAttrs (_: on: on) cfg.actions);

  agentConfig = pkgs.writeText "matrix-agent-host.json" (builtins.toJSON {
    host = config.networking.hostName;
    home = userConfig.homeDirectory;
    actions = enabledActions;
    denyRead = cfg.denyRead;
    projectsDir = cfg.projectsDir;
  });

  python = pkgs.python3;

  # Its own tools first, then the user's PATH (matrix, sm, and the system's
  # udisksctl, nmcli, clamdscan where the host has them).
  runtimeInputs = with pkgs; [
    coreutils findutils util-linux iproute2 procps gnugrep curl git file
    systemd pandoc imagemagick ffmpeg-headless
  ] ++ lib.optional cfg.officeConversions pkgs.libreoffice;

  agentHostBin = pkgs.writeShellScriptBin "matrix-agent-host" ''
    export PATH="${lib.makeBinPath runtimeInputs}''${PATH:+:$PATH}"
    exec ${python}/bin/python3 ${./matrix_agent_host.py} --config ${agentConfig} "$@"
  '';

  powerActions = [
    "org.freedesktop.login1.suspend"
    "org.freedesktop.login1.suspend-multiple-sessions"
    "org.freedesktop.login1.suspend-ignore-inhibit"
    "org.freedesktop.login1.hibernate"
    "org.freedesktop.login1.hibernate-multiple-sessions"
    "org.freedesktop.login1.hibernate-ignore-inhibit"
    "org.freedesktop.login1.power-off"
    "org.freedesktop.login1.power-off-multiple-sessions"
    "org.freedesktop.login1.power-off-ignore-inhibit"
    "org.freedesktop.login1.reboot"
    "org.freedesktop.login1.reboot-multiple-sessions"
    "org.freedesktop.login1.reboot-ignore-inhibit"
    "org.freedesktop.login1.lock-sessions"
  ];

  # Removable drives only: mounting a fixed system disk (filesystem-mount-system)
  # is not on the list.
  usbActions = [
    "org.freedesktop.udisks2.filesystem-mount"
    "org.freedesktop.udisks2.filesystem-mount-other-seat"
    "org.freedesktop.udisks2.filesystem-unmount-others"
    "org.freedesktop.udisks2.encrypted-unlock"
    "org.freedesktop.udisks2.eject-media"
    "org.freedesktop.udisks2.power-off-drive"
  ];

  polkitActions = lib.optionals cfg.actions.power powerActions
    ++ lib.optionals cfg.actions.usb usbActions;

  action = name: description: lib.mkOption {
    type = lib.types.bool;
    default = true;
    inherit description;
  };
in
{
  options.services.agent-host = {
    actions = {
      info = action "info" "Status: battery, network, public IP, internet, uptime, sleep/wake history, disks, memory, temperature, failed services, SSH logins, sessions, open ports, sudo use, background jobs.";
      files = action "files" "List, find, read (not keys or secrets), newest files, space used, virus scan.";
      power = action "power" "Lock, suspend, hibernate, power off, restart (polkit rule for the main user).";
      usb = action "usb" "List removable drives, mount and unmount them (udisks, polkit rule for the main user).";
      convert = action "convert" "Convert documents, images, audio and video; the result goes next to the file, never over one.";
      projects = action "projects" "The git projects under projectsDir: list, recent commits, status, one commit.";
      logs = action "logs" "`matrix log` and `matrix status`, read here (they fan out to every host).";
      backups = action "backups" "List syncs and backups (`matrix sync config`) and start one now.";
      music = action "music" "`sm music search` and `sm music install` (needs the storage manager here).";
    };

    denyRead = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "*/.ssh/*" "/etc/ssh/*" "*/.gnupg/*" "*/secrets/*" "*/.password-store/*"
        "*/.config/rbw/*" "*/.local/share/keyrings/*" "*/.config/rclone/*"
        "*.key" "*.pem" "*.p12" "*.kdbx" "*/.env" "*/.env.*" "*/.netrc" "*/.git-credentials"
        "*/app-secrets.json" "*/.local/share/matrix/*-chat.json"
        # The vault's API key and its fetched items (matrix/system/nx-vault).
        "/var/lib/matrix-vault/*" "/run/matrix-vault/*"
      ];
      description = ''
        Files whose contents are never read out, as shell patterns.

        They can still be listed and found by name. Matched against the path
        as given and as resolved (links followed). ~ is the user's home.
      '';
    };

    projectsDir = lib.mkOption {
      type = lib.types.str;
      # The main user's projects folder (home.projectsDirectory, set in the
      # host's home-manager.users.<user>), else ~/Projects.
      default = config.home-manager.users.${net.self.user}.home.projectsDirectory or "${net.self.home}/Projects";
      defaultText = lib.literalExpression "the main user's home.projectsDirectory (<home>/Projects)";
      description = ''
        Folder of the git projects the `projects` action reads.

        Laid out as <project>/branches/<branch> (the project manager's way);
        a plain git repository directly under it works too.
      '';
    };

    officeConversions = lib.mkOption {
      type = lib.types.bool;
      default = config.programs ? desktop;
      defaultText = lib.literalExpression "true where the host imports the desktop (modules/system/apps/desktop)";
      description = ''
        Add LibreOffice, for documents to and from PDF, DOCX and ODT.

        Large (about 1 GB), so only on the desktop by default. Without it,
        images, audio, video and Markdown still convert.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = agentKey != null && agentPub != "";
        message = ''
          services.agent-host needs the agent's SSH key in the vault: an SSH
          key item called matrix-ssh-agent (its private and public key), with a field
          host naming the machine that runs the agent tools.
        '';
      }
      {
        assertion = fromAddresses != [ ];
        message = ''
          services.agent-host: the host field of the vault's matrix-ssh-agent item is
          "${agentHost}", which has no vault note matrix-host-<name>, or which
          may not reach this machine (matrix.machine.access in its host file), so there is
          no address the agent's key could be allowed from.
        '';
      }
    ];

    environment.systemPackages = [ agentHostBin ];

    # restrict: no shell, no port/agent/X11 forwarding, no pty. command=: the
    # only program the key starts, with the request in SSH_ORIGINAL_COMMAND.
    users.users.${userConfig.userName}.openssh.authorizedKeys.keys = [
      ''restrict,from="${lib.concatStringsSep "," fromAddresses}",command="${agentHostBin}/bin/matrix-agent-host" ${agentPub}''
    ];

    # USB drives are mounted through udisks, which the desktop usually has
    # already; a server gets it here.
    services.udisks2.enable = lib.mkIf cfg.actions.usb (lib.mkDefault true);

    security.polkit.enable = lib.mkIf (polkitActions != [ ]) true;
    security.polkit.extraConfig = lib.mkIf (polkitActions != [ ]) ''
      // agent-host: ${userConfig.userName} may do these without a desktop
      // session — an SSH login is not "active" to polkit, so they would ask
      // for an admin password nobody is there to type.
      polkit.addRule(function (action, subject) {
        var allowed = ${builtins.toJSON polkitActions};
        if (subject.user === "${userConfig.userName}" && allowed.indexOf(action.id) !== -1) {
          return polkit.Result.YES;
        }
        return polkit.Result.NOT_HANDLED;
      });
    '';
  };
}
