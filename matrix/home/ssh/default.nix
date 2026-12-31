# ssh — the SSH client: this user's keys and connection settings.
#
# How it works:
#   1. On each rebuild, copies the key pair, authorized_keys and known_hosts
#      (the options below, from the vault) into ~/.ssh. Copies, not links, so
#      the file permissions are right. The key pair is the vault's ssh-main for
#      a machine that reaches all (matrix.machine.access), ssh-<its name> for
#      any other: a machine that reaches none (a test phone) has none, so it
#      gets no key to log in anywhere. authorized_keys is the keys of the
#      machines that may reach this one. A machine on the open internet
#      (osiris), trusted by none, keeps ssh-main's, as before.
#   2. Shares one connection per host for 10 minutes, and notices a dead
#      connection within about 30 seconds. On machines with ssh-link
#      (matrix/system/ssh-link), that shared connection to each
#      other machine is kept open all the time, and closed when it dies.
#   3. Knows every machine this one may reach (its access) by name,
#      Tailscale address and MagicDNS name, with its SSH port and user, so
#      `ssh mjolnir` (or `ssh 100.x.y.z`) reaches it on its own port without
#      -p; known_hosts has their host keys. A test phone off the tailnet is
#      known by its address on the local network.
#   4. A host key accepted by hand (`ssh` asked, you said yes) survives the
#      next rebuild, and known-hosts-import files it into the vault (the item
#      ssh-known_hosts, its field hosts) as soon as it is accepted: every machine
#      trusts the host after its next rebuild, as the host files hand those
#      keys back here (programs.ssh.acceptedHosts = vault.json "ssh-known_hosts"
#      "hosts";). The vault is fetched first, so a key another machine filed
#      meanwhile stays; off the tailnet the import tries again.
#   5. Connects to GitHub over SSH on port 443 so Git works on networks
#      that block port 22. Existing GitHub remote URLs stay the same.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/ssh ];
#              with the key pair and the known hosts: programs.ssh = { privateKey = vault."ssh-main".key;
#              publicKey = vault."ssh-main".pub; knownHosts = …; knownHostsOld = …; };
# Settings:    privateKey, publicKey, authorizedKeys (a public machine), knownHosts,
#              knownHostsOld and acceptedHosts (the keys accepted by hand), in the host file
#              from the vault
{ config, pkgs, lib, hostName, osConfig, ... }:
let
  cfg = config.programs.ssh;
  configConverter = import ../../helpers/config-converter.nix { inherit lib; };
  # A text from the vault: one string, or a list of lines.
  text = lib.types.either lib.types.str (lib.types.listOf lib.types.str);

  # Whether this machine is a trusted one, and whether it has a key pair (1. above): ssh-main when it reaches all,
  # its own otherwise, none when the vault has none; a public machine keeps ssh-main's. The pair itself is
  # privateKey and publicKey.
  inGroup = (net.self ? access) && !(net.self.public or false);
  hasKeyPair = !inGroup || net.self.keyPair != null;

  idRsa = pkgs.writeText "id_rsa" (configConverter.asText cfg.privateKey);
  idRsaPub = pkgs.writeText "id_rsa.pub" (configConverter.asText cfg.publicKey);
  authorizedKeys = pkgs.writeText "authorized_keys" (if inGroup
    then lib.concatMapStrings (line: line + "\n") net.authorizedKeys
    else configConverter.asText cfg.authorizedKeys);
  # Host keys accepted by hand on any machine, filed into the vault by known-hosts-import.
  acceptedHosts = config.programs.ssh.acceptedHosts;

  # Filing needs the vault's own program, which the nx-vault module installs.
  canFile = osConfig.programs ? nx-vault;
  knownHostsImport = import ./known-hosts-import.nix { inherit pkgs; };

  # The recorded hosts, plus every machine of the Matrix at its current
  # address and port, plus the keys accepted by hand. A host key is filed under "[address]:port" when the
  # port is not 22, so moving SSH to another port would otherwise make every
  # machine a stranger — and the /mnt/ssh-* mounts, which may not ask, would
  # refuse it.
  knownHosts = pkgs.writeText "known_hosts" (configConverter.asText cfg.knownHosts
    + lib.concatStrings (lib.concatLists (lib.mapAttrsToList
      (name: h: map
        (key: "${if h.sshPort == 22 then h.ip else "[${h.ip}]:${toString h.sshPort}"} ${key}\n")
        (net.hostKeys.${name} or [ ]))
      listed))
    + lib.concatMapStrings (line: line + "\n") acceptedHosts);
  knownHostsOld = pkgs.writeText "known_hosts.old" (configConverter.asText cfg.knownHostsOld);

  # One block per machine this one may reach, matched by any of its names,
  # from the vault notes: the port is not 22 anywhere, so a bare `ssh <host>`
  # needs it written down.
  net = (import ../../helpers/network-helper.nix { }).forHost hostName;
  # The machines it may reach, and itself (a login to itself over the tailnet).
  listed = net.reachable // lib.optionalAttrs (net.hosts ? ${hostName}) { ${hostName} = net.hosts.${hostName}; };
  hostPattern = name: h: lib.concatStringsSep " " (lib.unique [ name h.ip h.dns ]);
  hostBlocks = lib.mapAttrs'
    (name: h: lib.nameValuePair
      (hostPattern name h)
      {
        HostName = h.ip;
        Port = h.sshPort;
        User = h.user;
      })
    listed;

  # An existing ssh-link master would forward its own agent or none at
  # all. Give terminal logins and direct sudo calls a separate connection.
  # Match after the Host block so %p, host and user have their final values.
  sudoBlocks = lib.concatMapAttrs (name: h:
    let
      socket = osConfig.systemd.sockets."matrix-fingerprint-sudo-${name}" or null;
      match = kind: lib.nameValuePair
        ''Match host ${h.ip} user ${h.user} ${kind} exec "test %p = ${toString h.sshPort} && test -t 2"''
        (lib.hm.dag.entryAfter [ (hostPattern name h) ] {
          ControlMaster = false;
          ControlPath = "none";
          ControlPersist = false;
          # OpenSSH checks for a working IdentityAgent before forwarding.
          # Only the usual identity files may be used to log in.
          IdentitiesOnly = true;
          IdentityAgent = lib.head socket.listenStreams;
          ForwardAgent = lib.head socket.listenStreams;
        });
    in lib.optionalAttrs (h.nixos && socket != null) (builtins.listToAttrs [
      (match "sessiontype shell")
      (match ''sessiontype exec command "sudo,sudo *"'')
    ])) net.reachable;
in
{
  options.programs.ssh.privateKey = lib.mkOption {
    type = text;
    description = "The private half of this machine's group's key pair (~/.ssh/id_rsa). Private: set it in the host file from the vault.";
  };

  options.programs.ssh.publicKey = lib.mkOption {
    type = text;
    description = "The public half of that key pair (~/.ssh/id_rsa.pub). Set it in the host file from the vault.";
  };

  options.programs.ssh.authorizedKeys = lib.mkOption {
    type = text;
    description = ''
      The keys that may log in here, on a public machine (osiris).

      Any other machine lets in the keys of the machines that may reach it
      instead (matrix.machine.access in their host files). Set it in the host
      file from the vault.
    '';
  };

  options.programs.ssh.knownHosts = lib.mkOption {
    type = text;
    description = ''
      The machines' host keys, as known_hosts lines.

      Each machine this one may reach is added at its current address and
      port, and acceptedHosts after them. Private: set it in the host file
      from the vault.
    '';
  };

  options.programs.ssh.knownHostsOld = lib.mkOption {
    type = text;
    description = "The host keys known before, written to ~/.ssh/known_hosts.old. Private: set it in the host file from the vault.";
  };

  options.programs.ssh.acceptedHosts = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "[100.64.0.7]:2222 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA…" ];
    description = ''
      Host keys accepted by hand on any machine, as known_hosts lines.

      The known-hosts-import unit files them into the vault (the item
      ssh-known_hosts, its field hosts); a host reads them back from there:
      vault.json "ssh-known_hosts" "hosts".
    '';
  };

  config = {
    # Create .ssh directory with correct permissions
    home.file.".ssh/.keep" = {
      text = "";
    };

    # SSH keys need to be copied (not symlinked) with correct permissions
    home.activation.sshKeys = config.lib.dag.entryAfter [ "writeBoundary" ] (''
      install -d -m 700 $HOME/.ssh
    '' + (if hasKeyPair then ''
      install -m 600 ${idRsa} $HOME/.ssh/id_rsa
      install -m 644 ${idRsaPub} $HOME/.ssh/id_rsa.pub
    '' else ''
      # Its group has no key pair: no key here logs in anywhere.
      rm -f $HOME/.ssh/id_rsa $HOME/.ssh/id_rsa.pub
    '') + ''
      install -m 644 ${authorizedKeys} $HOME/.ssh/authorized_keys

      # known_hosts: what the vault says (knownHosts), plus every key accepted by hand since
      # the last rebuild (a line the last rebuild did not write, which
      # known_hosts.managed remembers). Those stay until they come back from
      # the vault (acceptedHosts), where known-hosts-import files them.
      prev="$HOME/.ssh/known_hosts.managed"
      [ -f "$prev" ] || prev=${knownHosts}
      accepted="$(grep -vxF -f "$prev" "$HOME/.ssh/known_hosts" 2>/dev/null || true)"
      install -m 644 ${knownHosts} $HOME/.ssh/known_hosts
      install -m 644 ${knownHosts} $HOME/.ssh/known_hosts.managed
      if [ -n "$accepted" ]; then
        printf '%s\n' "$accepted" | grep -vxF -f ${knownHosts} >> $HOME/.ssh/known_hosts || true
      fi
      install -m 644 ${knownHostsOld} $HOME/.ssh/known_hosts.old
    '');

    # Files keys accepted by hand into the vault: whenever known_hosts changes
    # (ssh writes an accepted key there), and once after each login and
    # rebuild. Off the tailnet the vault does not answer: tried again, ten
    # times at most in an hour, then at the next change or login. Nothing to
    # do on a machine without nx-vault.
    systemd.user.services.known-hosts-import = lib.mkIf canFile {
      Unit.Description = "File host keys accepted by hand into the vault";
      Unit.StartLimitIntervalSec = 3600;
      Unit.StartLimitBurst = 10;
      Install.WantedBy = [ "default.target" ];
      Service = {
        Type = "oneshot";
        ExecStart = "${pkgs.python3}/bin/python3 ${knownHostsImport} %h/.ssh/known_hosts %h/.ssh/known_hosts.managed ssh-known_hosts hosts";
        Restart = "on-failure";
        RestartSec = "2min";
      };
    };
    systemd.user.paths.known-hosts-import = lib.mkIf canFile {
      Unit.Description = "Watch ~/.ssh/known_hosts for host keys accepted by hand";
      Install.WantedBy = [ "default.target" ];
      Path.PathChanged = "%h/.ssh/known_hosts";
    };

    programs.ssh = {
      enable = true;
      enableDefaultConfig = false;
      settings = hostBlocks // sudoBlocks // {
        "github.com" = {
          HostName = "ssh.github.com";
          Port = 443;
          User = "git";
          # Both endpoints use the same keys. Check the existing known_hosts entry.
          HostKeyAlias = "github.com";
        };
        "*" = {
          ControlMaster = "auto";
          ControlPath = "~/.ssh/cm-%r@%h:%p";
          # Keep this short. A shared connection kept for hours outlives network
          # idle timeouts, and the next `git push` hangs on its dead socket.
          ControlPersist = "10m";
          # Keepalives let a dead connection be noticed (~30s) and closed,
          # instead of a command hanging on it for a minute and a half.
          ServerAliveInterval = 10;
          ServerAliveCountMax = 3;
          # A machine that is off fails in 10 seconds, not the TCP default (~2m).
          ConnectTimeout = 10;
          SetEnv = {
            TERM = "xterm-256color";
          };
        };
      };
    };

  };
}
