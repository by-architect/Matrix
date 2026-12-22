# ssh-link — keeps the SSH links to the other machines alive, and lets go of
# them cleanly when a machine goes away.
#
# How it works:
#   1. Every few seconds, for every machine this one may reach (its
#      matrix.machine.access: net.reachable), checks
#      whether it is reachable. With keepConnections on, that check is one
#      shared SSH connection kept open per machine (the same socket the
#      user's ssh, rsync, git and `sm` already look for), so they all reuse
#      one live login instead of each making its own.
#   2. A machine is "down" after downAfter misses in a row. Then its
#      /mnt/ssh-<name> mount is let go at once (stuck calls on it fail
#      instead of freezing the shell), its automount is stopped so the
#      folder is just an empty folder, and the shared connection is closed.
#   3. When the machine answers again, the automount comes back, so the next
#      `cd /mnt/ssh-<name>` mounts it again. A mount that stops answering
#      while the machine still looks up is let go too, and remounts on use.
#   4. State per machine in /run/matrix-ssh/<name> (JSON); `ssh-link status`
#      shows it. Changes are logged: journalctl -t matrix-ssh-link.
#
# Use it:      import it in a host: imports = [ …/matrix/system/ssh-link ];
#              (it brings the SSH module, matrix/system/ssh.nix, with it)
{ config, pkgs, lib, ... }:

let
  cfg = config.services.ssh-link;
  sshCfg = config.services.ssh;
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;   # every machine's address; net.self is this one
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  # The machines this one may reach (matrix.machine.access in its host file), the same as its /mnt/ssh-* mounts.
  otherHosts = net.reachable;

  hostsFile = pkgs.writeText "ssh-link-hosts.json" (builtins.toJSON (lib.mapAttrsToList
    (name: h: {
      inherit name;
      inherit (h) ip user;
      port = h.sshPort;
      mount = lib.optionalString sshCfg.mounts.enable "/mnt/ssh-${name}";
    })
    otherHosts));

  sshLink = printer.mkApp {
    name = "ssh-link";
    description = "Keep the SSH links to the other machines alive, and let go of dead ones.";
    usage = "ssh-link <command>";
    help = [
      {
        section = "Commands";
        items = [
          { action = "status"; desc = "Each machine: up or down, since when, its mount"; }
          { action = "watch"; desc = "Run the checker (the matrix-ssh-link service does this)"; }
        ];
      }
    ];
    paths = [
      { name = "state"; path = "/run/matrix-ssh/<machine>"; desc = "Each machine's state, as JSON"; }
    ];
    runtimeInputs = with pkgs; [ bash openssh gawk systemd util-linux ];
    preamble = ''
      HOSTS_FILE=${hostsFile}
      INTERVAL=${toString cfg.interval}
      DOWN_AFTER=${toString cfg.downAfter}
      ALIVE_INTERVAL=${toString cfg.aliveInterval}
      KEEP=${if cfg.keepConnections then "1" else "0"}
      LOCAL_USER=${net.self.user}
      LOCAL_HOME=${net.self.home}
      MATRIX_LOG_HOST="${config.networking.hostName}"
    '';
    text = import ./ssh-link-script.nix { };
  };
in
{
  imports = [ ../ssh.nix ];   # the SSH server and mounts it watches over

  options.services.ssh-link = {
    interval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = "Seconds between two checks of every machine.";
    };

    downAfter = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = ''
        Missed checks in a row before a machine counts as down.

        2 means one lost packet never tears a working mount away.
      '';
    };

    keepConnections = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Keep one shared SSH connection open to every reachable machine.

        Every ssh, rsync, git and `sm` call to that machine then reuses it
        (the user's ControlPath), with no new login, and its keepalives are
        the check itself. Off: the SSH port is only probed.
      '';
    };

    aliveInterval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 5;
      description = ''
        Seconds between keepalives on a shared connection.

        A dead link is noticed after two missed ones. Raise it to spare a
        phone's battery.
      '';
    };
  };

  config = {
    environment.systemPackages = [ sshLink ];

    systemd.services.matrix-ssh-link = {
      description = "Keep SSH links and /mnt/ssh-* mounts to the other machines working";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "tailscaled.service" ];
      serviceConfig = {
        ExecStart = "${sshLink}/bin/ssh-link watch";
        SyslogIdentifier = "matrix-ssh-link";        # journalctl -t matrix-ssh-link
        RuntimeDirectory = "matrix-ssh";
        RuntimeDirectoryPreserve = "yes";            # `ssh-link status` between restarts
        Restart = "always";
        RestartSec = "5s";
      };
    };
  };
}
