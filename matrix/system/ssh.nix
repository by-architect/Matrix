# ssh — the SSH server, and each machine this one may reach as a folder here.
#
# How it works:
#   1. Runs the SSH server on this machine's port, sshPort in its vault note matrix-host-<host>
#      (ssh.port), with the keys the host file gives from the vault
#      (privateKey and publicKey, or ownHostKey), so a reinstall keeps the
#      same identity.
#   2. Keys only: no passwords, no keyboard-interactive, no root login.
#   3. Only the machines that may reach this one get in (their
#      matrix.machine.access: net.reachedBy), by their Tailscale address
#      (AllowUsers <user>@<ip> for each one), and the port is opened on the
#      tailnet only. A machine added to the Matrix is let in on the next
#      rebuild when its access names this one (or is "all").
#   4. Lets in the keys of every machine that may reach this one (the
#      vault's matrix-ssh-<sshKey>, its authorizedKeys: the machines that reach all
#      share matrix-ssh-main, so its key gets in everywhere), and the ones other
#      modules add (agent-host's restricted key). A machine logs in with its
#      key pair, and is known by it (its host key): one that reaches no
#      machine (a test phone) has none, so it gets no key to log in
#      anywhere, and a host key of their own (ownHostKey, from the vault, and
#      ssh.hostKeyPub in their file).
#   5. mounts: every machine this one may reach (net.reachable) gets a folder
#      /mnt/ssh-<name>, which mounts its home over SSH on first use.
#   6. ssh-link (matrix/system/ssh-link) watches those machines:
#      it starts a folder's automount while its machine answers, and lets
#      the mount go the moment the machine is gone, so `cd` into it never
#      freezes. Without ssh-link the automounts are simply always on.
#
#   7. A phone configured by Seraph (hosts/<name>, matrix.machine.system = "android") turns on the
#      same module: the same port, keys, rules and host key. It has no
#      firewall, /etc or mounts of its own, so there sshd listens on
#      127.0.0.1 (Seraph's Tailscale passes the tailnet address on to it), the
#      host key goes to the phone as a Seraph secret, and the keys are listed
#      in the config.
#   8. On the phone, SSH sessions see its storage as Nixup's storage units
#      do: /storage/emulated/0 and /storage/<SD card id> (Android's own
#      /storage only apps may open). Nixup runs sshd in a view of the
#      phone's mounts as they were when it started, and an SD card Android
#      mounts later (at boot, once the phone is first unlocked) is missing
#      from it: sshd-storage then restarts sshd in a fresh view. The
#      sessions already open stay.
#
# Use it:      import it in a host: imports = [ …/matrix/system/ssh.nix ];
#              with its key pair: services.ssh = { privateKey = vault."matrix-ssh-main".key;
#              publicKey = vault."matrix-ssh-main".pub; }; or, on a machine with none, ownHostKey
# Before switching a machine to keys only: scripts/ssh-key-check.sh
{ config, options, pkgs, lib, ... }:

let
  cfg = config.services.ssh;

  # Who this machine is and belongs to: its vault note matrix-host-<name>.
  net = (import ../helpers/network-helper.nix { }).forHost config.networking.hostName;   # every machine's address; net.self is this one
  # The main user, from this machine's vault note matrix-host-<name>.
  userConfig = { userName = net.self.user; homeDirectory = net.self.home; };

  configConverter = import ../helpers/config-converter.nix { inherit lib; };
  # This machine's data (its port, its own host key's public half), from its vault note matrix-host-<name>.
  hostFile = (import ../helpers/host-data.nix { }).${config.networking.hostName};
  # A text from the vault: one string, or a list of lines.
  text = lib.types.either lib.types.str (lib.types.listOf lib.types.str);

  # This machine (its access: matrix.machine.access, 4. above) and the key pair it logs in with and is known by:
  # the vault's matrix-ssh-<sshKey> (matrix-ssh-main for a machine that reaches all, matrix-ssh-<its name> otherwise), which the host
  # file gives as privateKey and publicKey. None when the vault has none (it reaches no machine).
  self =
    if !(net.self ? access) || (net.self.public or false)
    then throw "matrix/system/ssh.nix: ${config.networking.hostName} is \"public\": true, so no machine trusts it: it sets up its own SSH (see hosts/osiris)."
    else net.self;
  hasKeyPair = self.keyPair != null;
  idRsa = pkgs.writeText "id_rsa" (configConverter.asText cfg.privateKey);
  idRsaPub = pkgs.writeText "id_rsa.pub" (configConverter.asText cfg.publicKey);

  # The keys let in: those of every machine that may reach this one, from its key pair (authorized_keys, or its
  # public key alone). The machines that reach all hold matrix-ssh-main, so its authorizedKeys are let in everywhere.
  authorizedKeyLines = net.authorizedKeys;
  authorizedKeys = pkgs.writeText "authorized_keys" (lib.concatMapStrings (line: line + "\n") authorizedKeyLines);

  # A host key of its own (ownHostKey, and hostKeyPub in its vault note), for a machine whose group has
  # no key pair, so the others know it before its first login; its type from the public key ("ssh-ed25519 …").
  ownHostKeyType =
    let kind = lib.head (lib.splitString " " (hostFile.ssh.hostKeyPub or "ssh-ed25519")); in
    if kind == "ssh-ed25519" then "ed25519" else if kind == "ssh-rsa" then "rsa" else "ecdsa";
  ownHostKeyText = configConverter.asText cfg.ownHostKey;

  linkEnabled = config.services ? ssh-link;   # the host imports matrix/system/ssh-link

  # Every machine this one may reach, from net (the vault notes, by access).
  otherHosts = lib.mapAttrsToList (name: h: h // { inherit name; }) net.reachable;


  # The addresses a login may come from: every machine in `allowedHosts`
  # (this one too, for a login to itself over the tailnet) and the extra
  # ones. Each becomes "<user>@<address>" in AllowUsers, so sshd itself turns
  # away anything else even if the firewall were ever off.
  allowedAddresses = lib.unique (
    lib.concatMap
      (name: lib.optional (net.hosts ? ${name}) net.hosts.${name}.ip)
      cfg.allowedHosts
    ++ cfg.extraAllowedAddresses);
  unknownHosts = lib.filter (name: !(net.hosts ? ${name})) cfg.allowedHosts;
  allowUsers = map (address: "${userConfig.userName}@${address}") allowedAddresses;

  # A Seraph phone has android.* options; anything else is NixOS, with a firewall, /etc and systemd mounts.
  nixos = !phone;
  phone = options ? android;

  mountPoint = host: "/mnt/ssh-${host.name}";

  mountOptions = host: lib.concatStringsSep "," [
    "allow_other"
    "_netdev"
    "port=${toString host.sshPort}"
    # The mount runs as root, which has no keys or known_hosts of its own,
    # so the user's are used.
    "IdentityFile=${userConfig.homeDirectory}/.ssh/id_rsa"
    "UserKnownHostsFile=${userConfig.homeDirectory}/.ssh/known_hosts"
    # Never wait on a prompt nobody can answer.
    "BatchMode=yes"
    # A machine that is off fails in 5 seconds instead of hanging whoever
    # opened the folder.
    "ConnectTimeout=5"
    # A dead link is noticed in ~10 seconds (was 45), and a short drop
    # (wifi change, sleep) reconnects by itself. A long one is ssh-link's job.
    "ServerAliveInterval=5"
    "ServerAliveCountMax=2"
    "reconnect"
  ]
  # The phone's ~/storage (Termux's dcim, downloads, shared, …) is links to
  # /storage/emulated/0/…, a path only the phone has; the phone follows them
  # instead, so they open as its folders here.
  + lib.optionalString (host.home == null) ",follow_symlinks";

  # Create mount configurations for each remote host
  createMountConfig = host: {
    # The remote home. The phone (Termux) has no /home, so its path is left
    # empty, which is "the login folder" on any SSH server.
    what = "${host.user}@${host.ip}:${if host.home != null then host.home else ""}";
    where = mountPoint host;
    type = "fuse.sshfs";
    options = mountOptions host;
    # A rebuild that changes only the options remounts in place, and sshfs
    # has no remount ("fuse: unknown option(s): -o remount"): the old mount
    # stayed, without the new options, until it happened to be let go. Named
    # as a restart trigger, a change of options unmounts and mounts again.
    restartTriggers = [ (mountOptions host) ];
    mountConfig = {
      # The whole mount attempt, login included, gives up after 15 seconds.
      TimeoutSec = "15s";
      # Unmount even while something has the folder open, as ssh-link does
      # (umount -l), so that restart is never refused as "target is busy".
      LazyUnmount = true;
    };
    # (This used to set ConditionHost = <ip>, but ConditionHost compares
    # against this machine's own host name, so every mount was skipped.)
  };

  # Create automount configurations
  createAutomountConfig = host: {
    where = mountPoint host;
    # With ssh-link, it starts the automount only while the machine answers;
    # an automount left on for a machine that is off made every look into
    # /mnt (a file manager, an indexer) try a 5-second mount, again and again.
    wantedBy = lib.optional (!linkEnabled) "multi-user.target";
    # Unmount after 5 idle minutes, so a machine that goes away is not held.
    automountConfig.TimeoutIdleSec = "300";
  };

in
{
  options.services.ssh = {
    port = lib.mkOption {
      type = lib.types.port;
      default = net.self.sshPort or 22;
      defaultText = lib.literalExpression "sshPort in this machine's vault note matrix-host-<name>";
      description = ''
        Port the SSH server listens on.

        Read from this host's JSON, where every other machine (ssh-link, the
        /mnt/ssh-* mounts, `matrix`, `sm`) reads it too, so change it there
        rather than here or they stop finding this machine.
      '';
    };

    passwordLogin = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Allow logging in over SSH with a password, not only a key.

        Off: only the keys of the groups that may reach this one get in
        (the vault's matrix-ssh-<sshKey>: authorizedKeys).
        scripts/ssh-key-check.sh shows whether every machine can reach every
        other one with its key; run it before turning this off on a machine
        you only reach over SSH.
      '';
    };

    allowedHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ config.networking.hostName ] ++ lib.attrNames net.reachedBy;
      defaultText = lib.literalExpression "this host, and every host that may reach it (matrix.machine.access in their host files)";
      example = [ "nebuchadnezzar" "logos" ];
      description = ''
        Machines that may log in here, by their name (hosts/<name>).

        Each one's Tailscale address goes into AllowUsers, so a login from
        any other address is refused by sshd even when the firewall would
        let it through. The default follows the machines' access: a
        new host JSON in a group that may reach this one is allowed on the
        next rebuild, and a machine whose group may not (a test phone) never
        is.
      '';
    };

    extraAllowedAddresses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "127.0.0.1" ];
      example = [ "127.0.0.1" "100.64.0.0/10" ];
      description = ''
        Addresses allowed besides `allowedHosts`, single or CIDR.

        127.0.0.1 lets a program on this machine log in to it (the agent
        tools do, with their own restricted key).
      '';
    };

    tailnetOnly = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Open the SSH port on the tailnet (tailscale0) only.

        Off opens it on every network card, which a laptop on a café's
        Wi-Fi does not want.
      '';
    };

    privateKey = lib.mkOption {
      type = text;
      description = ''
        The private half of this machine's key pair: its host key (and on a phone, its user's key).

        Read only when it has a key pair (the vault's matrix-ssh-<sshKey>: matrix-ssh-main
        for a machine whose access is "all", matrix-ssh-<its name> for any other).
        Private: set it in the host file from the vault.
      '';
    };

    publicKey = lib.mkOption {
      type = text;
      description = ''
        The public half of that key pair.

        Read only when the group has a key pair. Set it in the host file from
        the vault.
      '';
    };

    ownHostKey = lib.mkOption {
      type = lib.types.nullOr text;
      default = null;
      description = ''
        A host key of its own, for a machine whose group has no key pair (a test phone).

        Its public half is hostKeyPub in its vault note matrix-host-<host>. null:
        none, and sshd makes its own. Private: set it in the host file from
        the vault.
      '';
    };

    mounts.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Mount each reachable machine's home folder at /mnt/ssh-<name>.

        The machines this one may reach: its matrix.machine.access, in
        its host file. Over SSH (sshfs), mounted on first use and
        skipped while that machine is off. Needs `enable` too.
      '';
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = unknownHosts == [ ];
          message = ''
            services.ssh.allowedHosts names
            ${lib.concatStringsSep ", " unknownHosts}, which has no file in
            the vault notes. Known hosts: ${lib.concatStringsSep ", " (lib.attrNames net.hosts)}.
          '';
        }
        {
          assertion = allowedAddresses != [ ];
          message = ''
            services.ssh lets nobody in: allowedHosts and
            extraAllowedAddresses are both empty, so sshd would refuse every
            login, yours included.
          '';
        }
        {
          # A machine without a key pair takes a host key of its own: matrix-ssh-main's would hand every machine's key to it.
          assertion = hasKeyPair || cfg.ownHostKey == null || hostFile.ssh ? hostKeyPub;
          message = ''
            services.ssh.ownHostKey is set, but the vault note matrix-host-${config.networking.hostName} has no
            ssh.hostKeyPub ("<type> <key>", the first two words of its .pub), which the other machines
            know it by.
          '';
        }
        {
          assertion = self.access == [ ] || hasKeyPair;
          message = ''
            ${config.networking.hostName} may reach machines (matrix.machine.access in its host file), but the
            vault has no key pair for it to log in with: the item matrix-ssh-${self.sshKey} (key, pub,
            authorizedKeys). The host file then sets services.ssh.privateKey and publicKey from it.
          '';
        }
      ];

      services.openssh = {
        enable = true;
        settings = {
          PasswordAuthentication = cfg.passwordLogin;
          KbdInteractiveAuthentication = cfg.passwordLogin;
          PubkeyAuthentication = true;
          # Both: the user's own file (home-manager writes it from secrets)
          # and the one NixOS writes from users.users.<name>.openssh, where
          # agent-host puts its restricted key.
          AuthorizedKeysFile = "%h/.ssh/authorized_keys /etc/ssh/authorized_keys.d/%u";
          PermitRootLogin = "no";
          X11Forwarding = false;
          AllowUsers = allowUsers;
          # IPv4 only. The allowed addresses are the hosts' IPv4 tailnet
          # addresses; a client that reached this machine by its MagicDNS
          # name over IPv6 would come from an address not on the list and be
          # refused. Without an IPv6 listener its ssh falls back to IPv4.
          AddressFamily = "inet";
          # Sessions over one connection. Every ssh shares one connection
          # per machine (ControlMaster in matrix/home/ssh), and
          # ssh-link keeps it open, so a sync pair's checks and rsyncs, the
          # path picker and the mounts all open theirs on it. At sshd's
          # default 10 a burst was refused ("no more sessions") and the
          # command on the other end failed.
          MaxSessions = 64;
        };
        ports = [ cfg.port ];
        # Opened below, on the tailnet only. NixOS would open `ports` on every
        # network card.
        openFirewall = false;
      };
    }

    # tailnetOnly: sshd listens on this machine's tailnet address, and on
    # 127.0.0.1 for programs on this machine (the agent tools), never on a
    # Wi-Fi or cable address, firewall or not. tailscale0 gets its address
    # after sshd starts at boot, so sshd may bind an address not up yet.
    (lib.optionalAttrs nixos (lib.mkIf cfg.tailnetOnly {
      services.openssh.listenAddresses = [
        { addr = net.self.ip; port = cfg.port; }
        { addr = net.localhost; port = cfg.port; }
      ];
      # mkDefault: the tailscale module sets the same for Docker's ports.
      boot.kernel.sysctl."net.ipv4.ip_nonlocal_bind" = lib.mkDefault 1;
    }))

    (lib.optionalAttrs nixos {
      networking.firewall =
        if cfg.tailnetOnly
        then { interfaces."tailscale0".allowedTCPPorts = [ cfg.port ]; }
        else { allowedTCPPorts = [ cfg.port ]; };

      # Keys allowed to log in, from secrets (a file in the Nix store).
      users.users.${userConfig.userName} = {
        openssh.authorizedKeys.keyFiles = [
          authorizedKeys
        ];
      };
    })

    # This machine's own SSH identity, from the vault, so it survives a
    # reinstall and other machines never see a "host key changed" warning:
    # its key pair (privateKey, publicKey), or a host key of its own
    # (ownHostKey, 4. above). With
    # neither, sshd makes its own on its first start.
    (lib.optionalAttrs nixos (lib.mkIf hasKeyPair {
      services.openssh.hostKeys = [
        {
          path = "/etc/ssh/ssh_host_rsa_key";
          type = "rsa";
          bits = 4096;
        }
      ];

      environment.etc = {
        "ssh/ssh_host_rsa_key" = {
          source = idRsa;
          mode = "0600";
        };
        "ssh/ssh_host_rsa_key.pub" = {
          source = idRsaPub;
          mode = "0644";
        };
      };
    }))

    (lib.optionalAttrs nixos (lib.mkIf (!hasKeyPair && cfg.ownHostKey != null) {
      services.openssh.hostKeys = [ { path = "/etc/ssh/ssh_host_${ownHostKeyType}_key"; type = ownHostKeyType; } ];
      environment.etc = {
        "ssh/ssh_host_${ownHostKeyType}_key" = {
          text = ownHostKeyText;
          mode = "0600";
        };
        "ssh/ssh_host_${ownHostKeyType}_key.pub" = {
          text = hostFile.ssh.hostKeyPub + "\n";
          mode = "0644";
        };
      };
    }))

    (lib.optionalAttrs phone {
      # Seraph's Tailscale runs in userspace (no tailscale0) and passes the
      # tailnet address's connections on to 127.0.0.1.
      services.openssh.listenAddresses = [ { addr = net.localhost; port = cfg.port; } ];
      # The phone's storage in sshd's view (8. above), as Nixup gives a unit
      # whose user is in Android's storage groups (Units.kt's STORAGE): a
      # /storage of its own, with the real folders bound under it, which the
      # login user (in media_rw) may use. sshd runs as root, which Nixup
      # never gives one. A mount that fails leaves the sessions without that
      # folder, never without sshd.
      systemd.services.sshd.preStart = lib.mkAfter ''
        storage_view() {
          ${pkgs.util-linux}/bin/mount -t tmpfs -o mode=0755,nosuid,nodev sshd-storage /storage || return 1
          ${pkgs.coreutils}/bin/mkdir -p /storage/emulated/0 /storage/self
          ${pkgs.util-linux}/bin/mount --bind /data/media/0 /storage/emulated/0 \
            || echo "sshd: the phone's storage (/data/media/0) is not in the sessions' /storage"
          ${pkgs.coreutils}/bin/ln -sfn /storage/emulated/0 /storage/self/primary
          for card in /mnt/media_rw/*; do
            [ -d "$card" ] || continue
            ${pkgs.coreutils}/bin/mkdir -p "/storage/''${card##*/}"
            ${pkgs.util-linux}/bin/mount --bind "$card" "/storage/''${card##*/}" \
              || echo "sshd: the SD card $card is not in the sessions' /storage"
          done
        }
        storage_view || echo "sshd: no /storage of its own; the sessions see Android's, which only apps may open"
      '';

      # A card Android mounted after sshd started (at boot, once the phone is
      # first unlocked; or put in later) is not in sshd's view: sshd is
      # stopped, and Nixup starts it again 5 seconds later (Restart) in a
      # fresh view that has it. Only the listener ends (KillMode = process):
      # the sessions open stay, with the view they had. At most every 10
      # minutes, so a card that keeps coming and going cannot keep SSH down.
      systemd.services.sshd-storage = {
        description = "Restarts sshd when an SD card is mounted after it started, so SSH sessions see it";
        wantedBy = [ "multi-user.target" ];
        after = [ "sshd.service" ];
        path = with pkgs; [ procps coreutils ];
        serviceConfig = {
          Restart = "always";
          RestartSec = 10;
        };
        script = ''
          restarted=0
          while sleep 10; do
            pid="$(pgrep -o -f '/bin/sshd -D')" || continue
            [ -e "/proc/$pid/root/" ] || continue
            # Each card mounted in Android's view (init's) whose folder in
            # sshd's /storage is another file system, or missing.
            stale=""
            for card in /proc/1/root/mnt/media_rw/*; do
              [ -d "$card" ] || continue
              [ "$(stat -f -c %T "$card" 2> /dev/null)" != tmpfs ] || continue   # the bare folder: not mounted yet
              id="''${card##*/}"
              [ "$(stat -c %d "$card" 2> /dev/null)" = "$(stat -c %d "/proc/$pid/root/storage/$id" 2> /dev/null)" ] && continue
              stale="$id"
              break
            done
            [ -n "$stale" ] || continue
            now="$(date +%s)"
            [ $((now - restarted)) -ge 600 ] || continue
            restarted=$now
            echo "The SD card $stale was mounted after sshd started: restarting sshd in a fresh view, so SSH sessions see it"
            kill -TERM "$pid" || true
          done
        '';
      };

      # The keys themselves: the phone builds nothing, so no file of them.
      users.users.${userConfig.userName}.openssh.authorizedKeys.keys = authorizedKeyLines;
    })

    # The phone's SSH identity: its key pair (4. above), sent to the
    # phone at each build as a file only root can read (never into its
    # profile), as its host key and the login user's key.
    (lib.optionalAttrs phone (lib.mkIf hasKeyPair {
      services.openssh.hostKeys = [ { path = "/data/adb/seraph/secrets/ssh_host_rsa_key"; type = "rsa"; bits = 4096; } ];
      android.secrets."ssh_host_rsa_key".text = configConverter.asText cfg.privateKey;
      # The login user's own key pair, as the PCs' ssh module gives theirs (the
      # same matrix-ssh-main key, which GitHub knows), so `ssh` and git over SSH work
      # from the phone. Copied as root from that secret at each build and each
      # start of the phone, never through Nix's store, which every user of the
      # phone can read.
      system.activationScripts.loginUserSshKey = {
        deps = [ "users" ];
        text = let
          home = config.users.users.${userConfig.userName}.home;
          owner = userConfig.userName;
        in ''
          install -d -m 700 -o ${owner} -g ${owner} ${home}/.ssh
          install -m 600 -o ${owner} -g ${owner} ${config.android.secrets."ssh_host_rsa_key".path} ${home}/.ssh/id_rsa
          install -m 644 -o ${owner} -g ${owner} ${idRsaPub} ${home}/.ssh/id_rsa.pub
        '';
        undo = ''
          rm -f ${config.users.users.${userConfig.userName}.home}/.ssh/id_rsa ${config.users.users.${userConfig.userName}.home}/.ssh/id_rsa.pub
        '';
      };
    }))

    # A phone whose group has no key pair (a test phone): a host key of its
    # own, the same way, and no key for its user: it logs in nowhere.
    (lib.optionalAttrs phone (lib.mkIf (!hasKeyPair && cfg.ownHostKey != null) {
      services.openssh.hostKeys = [ { path = config.android.secrets."ssh_host_${ownHostKeyType}_key".path; type = ownHostKeyType; } ];
      android.secrets."ssh_host_${ownHostKeyType}_key".text = ownHostKeyText;
    }))

    (lib.optionalAttrs nixos (lib.mkIf cfg.mounts.enable {
      environment.systemPackages = with pkgs; [ sshfs ];
      programs.fuse.userAllowOther = true;

      # One mount point per other machine.
      # Owned by the local user: the remote user's name may not exist here.
      systemd.tmpfiles.rules = map
        (host:
          "d ${mountPoint host} 0755 ${userConfig.userName} users -"
        )
        otherHosts;

      systemd.mounts = map createMountConfig otherHosts;
      systemd.automounts = map createAutomountConfig otherHosts;
    }))
  ];
}
