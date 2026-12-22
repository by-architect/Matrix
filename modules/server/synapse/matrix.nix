# matrix — every log of every machine (`matrix log`) in one Matrix room.
#
# How it works:
#   1. A small program logs in as a normal Matrix user (matrix, made on first
#      start) and makes the room "Matrix", with the owners invited.
#   2. It follows `matrix log … --watch` here, which reads every machine over
#      SSH: every record this repo writes, journald's own errors and logins,
#      and every log file `matrix log` knows (but `exclude`). Each new record
#      is posted once; what was there before the first start is not.
#   3. Failed SSH logins and machines going up or down come at once, one
#      line each. By default the room leaves out routine successful logins
#      (notifyLogins), SSH link updates (skip), network scans (newDeviceHosts),
#      the rest of an SSH session (pam, logind), file changes (fct,
#      postFileChanges) and other failures and warnings (postErrors).
#   4. Security alerts are urgent (`rules`, urgent): a machine that started
#      or woke up (the phone too), a wrong password or PIN anywhere, an SSH
#      login from an address or with a key that is not yours, sudo refused,
#      an account changed. Each one notifies at once, every time, before
#      anything else waiting, with what happened as its first line; one from
#      a machine that was away is still posted when it comes back (up to
#      urgentCatchUpHours later).
#   5. Every minute the room checks current disk usage on each monitored
#      computer and phone. It warns at 80% used and goes critical at 90%.
#      Each disk gets its own reminder after storage-watch.remindHours.
#      Other important events include the VPN failing, a boot that ended
#      in a crash, a USB disk that stopped answering, kernel disk, USB and
#      memory errors, or a disk that did not mount. These events mention
#      the owners once within repeatHours. Other posted records like
#      rebuilds are quiet notices. Syncs (sync-backup-manager's
#      rsync, Syncthing, git-sync, vdirsyncer) are not posted at all
#      (`skip`); they stay in `matrix log`.
#   6. A log that writes about every minute (busyAfter records within
#      digestMinutes) waits: every 10 minutes its important records (and,
#      with postErrors, its failures: digestStatuses) come together in one
#      message, which notifies only when one of them is important; the
#      records that went fine are not posted, and nothing is sent when there
#      is none. So do quiet records past quietLimit in those 10 minutes, so
#      the room stays readable when every machine is busy. Urgent records
#      and the short lines never wait.
#   7. With postFileChanges, file changes never come one by one: fct's
#      commands (cp, mv, rm, downloads, git clone) and fct-watch's changes
#      by any program wait, and once an hour (fileSummaryMinutes) one quiet
#      message sums them up per machine: how many files were created,
#      updated, deleted and moved, where and by which program, the commands
#      that ran, and what failed.
#   8. Each log reconnects independently. The bridge reads recent records
#      and follows live ones in one pass, including after a disconnect.
#      Security logs have their own history even when `all` is busy.
#   9. `matrix-bridge-test` shows what the newest records would become,
#      posting nothing, to try the rules.
#  10. Public advisories go to a separate Security room. Only NixOS
#      releases and this fleet's actual update starts belong in Matrix.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/matrix.nix ];
#              (it brings Synapse and the matrix command with it)
# Settings:    password (the bot's), from the vault in the host file
{ config, pkgs, lib, ... }:
let
  cfg = config.services.synapse.bridges.matrix;
  user = config.services.synapse.user;   # the main user, whom Synapse's bridges run as
  hostName = config.networking.hostName;
  # Use the same trusted machines as matrix log. Only connection details
  # belong in the bridge configuration, never a machine's private keys.
  net = (import ../../../matrix/helpers/network-helper.nix { }).forHost hostName;
  storageHosts = lib.mapAttrs (_: h: { inherit (h) ip sshPort user system; })
    (lib.filterAttrs (_: h: h.nixos || h.seraph)
      (net.reachable // lib.optionalAttrs (net.hosts ? ${hostName}) { ${hostName} = net.self; }));
  statePath = "${config.services.synapse.dataPath}/matrix";
  serverName = config.services.synapse.serverName;

  password = cfg.password;

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  # One directory, because the program imports the shared Matrix client from
  # beside itself.
  bridgeSrc = pkgs.runCommand "matrix-bridge-src" { } ''
    mkdir -p $out
    cp ${import ./matrix-bridge-script.nix { inherit pkgs; }} $out/bridge.py
    cp ${import ./matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
    cp ${./security_news.py} $out/security_news.py
  '';

  bridgeConfig = pkgs.writeText "matrix-bridge.json" (builtins.toJSON {
    statePath = "${statePath}/state.db";
    homeserver = "http://127.0.0.1:${toString config.services.synapse.port}";
    matrix = "${cfg.matrixPackage}/bin/matrix";
    nixosRelease = config.system.nixos.release;
    inherit password hostName storageHosts;
    ssh = "${pkgs.openssh}/bin/ssh";
    storageRemindHours = config.services.storage-watch.remindHours or 6;
    inherit (cfg) login displayName roomName exclude skip rules newDeviceHosts repeatHours
      storageWarnPercent storageCriticalPercent
      digestMinutes digestStatuses busyAfter quietLimit digestLines fileSummaryMinutes
      backlog catchUpHours urgentCatchUpHours refreshMinutes
      postFileChanges postErrors notifyLogins loginBurstSeconds;
    owners = map (u: "@${u}:${serverName}") cfg.owners;
  });

  bridge = pkgs.writeShellScriptBin "matrix-bridge" ''
    exec ${python}/bin/python3 ${bridgeSrc}/bridge.py --config ${bridgeConfig} "$@"
  '';

  # The dry run, for a person: what the newest records would become.
  bridgeTest = pkgs.writeShellScriptBin "matrix-bridge-test" ''
    exec ${bridge}/bin/matrix-bridge --test "''${1:-1000}"
  '';

  # sshd logs rejected keys and other failed methods at info level too.
  # Match the actual failure, leaving out the subsequent "Connection closed
  # by invalid user" line. The password watcher covers local PAM failures.
  authFailures = lib.concatStringsSep "|" [
    "^Invalid user "
    "^Failed [^ ]+ for (?:invalid user )?[^ ]+ from "
    "not allowed because"            # a real user that may not log in here (root, AllowUsers)
    "Failed keyboard-interactive"
    "maximum authentication attempts"
    "Too many authentication failures"
    "Authentication refused"
  ];

  # Kernel errors about the hardware: disks and file systems, USB, memory,
  # heat. Other kernel errors (ACPI tables, firmware quirks at every boot)
  # stay quiet.
  kernelDeviceErrors = lib.concatStringsSep "|" [
    "I/O error"
    "critical medium error"
    "critical target error"
    "Medium Error"
    "ata[0-9.]+: (exception|failed command|SError)"
    "nvme[0-9n]*: .*(timeout|controller is down|Removing after probe failure|resetting controller)"
    "EXT4-fs (error|warning)"
    "BTRFS (error|critical|warning)"
    "XFS .*([Cc]orrupt|error)"
    "FAT-fs .*error"
    "Buffer I/O error"
    "blk_update_request"
    "device descriptor read"
    "unable to enumerate USB device"
    "Maybe the USB cable is bad"
    "Hardware Error"
    "Machine check"
    "temperature above threshold"
    "Out of memory"
    "Memory failure"
  ];

  # A disk or other storage that did not mount, or did not show up. Other
  # services failing to start stay quiet: on the laptop vdirsyncer and syncs
  # fail that way every few minutes while it is offline.
  mountFailures = lib.concatStringsSep "|" [
    "Failed to mount "
    "Timed out waiting for device"
  ];

  # The record fields a rule or a skip entry needs, and the text it looks for.
  matchOptions = {
    match = lib.mkOption {
      type = lib.types.attrsOf (lib.types.either lib.types.str (lib.types.listOf lib.types.str));
      default = { };
      example = { service = "storage-watch"; status = [ "warn" "fail" ]; };
      description = ''
        Record fields the rule needs, as `matrix log --json` prints them.

        Every field listed must match; for one field, any of its values
        will do. Records journald wrote itself (the `system` and `login`
        kinds) have service "systemd" and the program as command:
        "kernel", "sshd".
      '';
    };

    pattern = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "I/O error|EXT4-fs error";
      description = ''
        A regular expression the record's text must contain.

        Searched in its log, data and name fields, as Python reads it.
      '';
    };
  };

  skipType = lib.types.submodule { options = matchOptions; };

  ruleType = lib.types.submodule {
    options = matchOptions // {
      notify = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Whether the records this rule takes are important.

          Important records notify. false keeps them quiet, which a rule
          early in the list can use to keep records away from a later one.
        '';
      };

      urgent = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Notify each record at once, every time.

          Never silenced as the same news (repeatHours), never held for the
          digest, sent before every record waiting, with what happened
          (the record's log) as the first line of the notification, and
          still posted when its machine comes back after up to
          urgentCatchUpHours away. For security alerts.
        '';
      };
    };
  };
in
{
  imports = [
    ./.                               # Synapse itself (this folder)
  ];

  options.services.synapse.bridges.matrix = {
    matrixPackage = lib.mkOption {
      type = lib.types.package;
      description = "The `matrix` command whose logs it follows. Set it in the host file (config.services.matrix.package).";
    };

    isAppservice = lib.mkOption {
      type = lib.types.bool;
      default = false;
      internal = true;
      readOnly = true;
      description = ''
        Always false: this bridge is not an appservice.

        It writes no registration.yaml, and Synapse will not start if it is
        pointed at a missing file.
      '';
    };

    login = lib.mkOption {
      type = lib.types.str;
      default = "matrix";
      description = ''
        Matrix user name the bridge logs in as.

        Made on first start with `password`.
      '';
    };

    password = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Password of the bridge's Matrix user (`login`): a long random text.

        While it is empty the bridge does not run. Private: set it in the host
        file from the vault.
      '';
    };

    displayName = lib.mkOption {
      type = lib.types.str;
      default = "Matrix";
      description = "Name the bridge's user shows in the room.";
    };

    roomName = lib.mkOption {
      type = lib.types.str;
      default = "Matrix";
      description = ''
        Name of the room the logs are posted in.

        The bridge makes the room on first start and keeps posting there:
        changing this later does not rename or move it (rename it in a
        client instead).
      '';
    };

    owners = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ config.services.synapse.admin.username ];
      defaultText = lib.literalExpression "[ the admin user ]";
      description = ''
        Matrix users invited to the room, as admins, and notified.

        User names without @ or :server. Important records mention them.
        They are invited when the room is made, so a name added later is
        not invited by itself.
      '';
    };

    exclude = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "chat" ];
      example = [ "chat" "file-watch" ];
      description = ''
        Kinds of `matrix log` not to post.

        Every kind is followed but these. "chat" is every bridged chat
        message, which is in Matrix already.
      '';
    };

    skip = lib.mkOption {
      type = lib.types.listOf skipType;
      default = [
        # File syncs: sync-backup-manager's rsync pairs and Syncthing. Its
        # borg backups, restores and drive news are still posted.
        { match = { service = "sync-backup-manager"; command = "rsync"; }; }
        { match = { service = "syncthing"; }; }
        # The git repos and the calendar and contacts.
        { match = { service = [ "git-sync" "vdirsyncer-sync" ]; }; }
        { match = { service = "ssh-link"; }; }
      ];
      defaultText = lib.literalExpression "[ rsync pairs, Syncthing, git-sync, vdirsyncer, ssh-link ]";
      example = lib.literalExpression ''
        # Only Syncthing's and git-sync's that went fine are left out:
        [ { match = { service = [ "syncthing" "git-sync" ]; status = [ "success" "started" ]; }; } ]
      '';
      description = ''
        Records not to post at all, whatever the rules say.

        An entry takes a record the way a rule does (match and pattern).
        What it takes stays in `matrix log`, and `matrix-bridge-test`
        counts it. Entries here replace the default list; add to it with
        `lib.mkAfter [ … ]`, or set `[ ]` to allow syncs and link updates again.
      '';
    };

    rules = lib.mkOption {
      type = lib.types.listOf ruleType;
      default = [
        # ── security alerts: at once, every time ─────────────────────────
        { match = { service = "matrix"; command = "security-update"; status = "started"; }; urgent = true; }
        # A machine started: security-manager's boot watcher on the PCs,
        # boot-watch on the phone.
        { match = { command = "boot"; status = "started"; }; urgent = true; }
        # A PC woke up from sleep (a laptop opened again).
        { match = { command = "wake"; status = "started"; }; urgent = true; }
        # A wrong password or PIN: security-manager's password watcher on the
        # PCs, password-watch on the phone. (A fingerprint the phone does not
        # know is "warn", and stays quiet.)
        { match = { command = "password"; status = "fail"; }; urgent = true; }
        # An SSH login from an address or with a key that is not yours, as
        # root or with a password; sudo refused; an account changed.
        { match = { command = "access"; status = [ "warn" "fail" ]; }; urgent = true; }
        # A failed login, over SSH.
        { match = { service = "systemd"; }; pattern = authFailures; urgent = true; }
        # ── security ─────────────────────────────────────────────────────
        # The VPN could not connect, or Tor's switch failed.
        { match = { service = "openvpn"; status = [ "warn" "fail" ]; }; }
        { match = { service = "tor"; status = [ "warn" "fail" ]; }; }
        # ── devices ──────────────────────────────────────────────────────
        # A boot that did not end cleanly: a crash, a freeze or a power cut.
        { match = { service = "security-manager"; command = "boot"; status = "fail"; }; }
        # Storage errors, including unreadable disks and exhausted inodes.
        # Space usage has its own thresholds and reminders below.
        { match = { service = "storage-watch"; status = [ "warn" "fail" ]; }; }
        # A USB disk stopped answering and had to be remounted.
        { match = { service = "drive-recover"; status = [ "warn" "fail" ]; }; }
        # Disk, file system, USB, memory or heat errors from the kernel.
        { match = { service = "systemd"; command = "kernel"; }; pattern = kernelDeviceErrors; }
        # A disk or other storage that did not mount.
        { match = { service = "systemd"; }; pattern = mountFailures; }
      ];
      defaultText = lib.literalExpression "[ security and device trouble, see the module ]";
      example = lib.literalExpression ''
        # Rebuilds too: a new system generation on any machine.
        lib.mkAfter [ { match = { service = "security-manager"; command = "build"; }; } ]
        # A laptop opened again posted quietly, not notified:
        # lib.mkBefore [ { match = { command = "wake"; }; notify = false; } ]
      '';
      description = ''
        Which records are important or urgent; the first rule that takes a record decides.

        A record no rule takes is quiet, like a rebuild.
        A failure, warning or file change is then left out entirely
        (postErrors, postFileChanges). Rules here replace the
        default list; add to it with `lib.mkAfter [ … ]` (or mkBefore, to win
        over it).
      '';
    };

    storageWarnPercent = lib.mkOption {
      type = lib.types.ints.between 1 99;
      default = 80;
      description = "Disk usage percentage that triggers a warning in the Matrix room.";
    };

    storageCriticalPercent = lib.mkOption {
      type = lib.types.ints.between 2 100;
      default = 90;
      description = "Disk usage percentage that triggers a critical alert in the Matrix room.";
    };

    repeatHours = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 6;
      description = ''
        Hours the same important news stays quiet after it notified.

        A disk error repeated several times: the first one
        notifies, the repeats are posted without a notification. Numbers do
        not count, so the same error on another block is the same news. 0
        notifies every time.
      '';
    };

    newDeviceHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Machines whose network scans and new devices appear in the room.

        Empty by default. Scans stay available in `matrix log network-device`.
        On a listed machine a previously unseen device triggers a notification.
      '';
    };

    digestMinutes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = ''
        Minutes a busy log's records wait, to come together in one message.

        The message is sent on the clock (at :00, :10, :20 … for 10), with
        what every busy log wrote in that time that digestStatuses shows;
        when none of it is, nothing is sent.
      '';
    };

    digestStatuses = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "fail" ];
      example = [ "warn" "fail" ];
      description = ''
        Statuses of a busy log's records that the digest shows.

        Only these, and important records, are in it; a busy log's other
        records (its syncs and logins that went fine) are not posted, and
        stay in `matrix log`. Records journald wrote itself are "fail" for
        an error and "warn" for a warning, of which there are many.
      '';
    };

    busyAfter = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3;
      description = ''
        Records of one log within digestMinutes that make it busy.

        A log is one machine's service and command (sync-backup-manager's
        rsync on mjolnir). Its first records are sent one by one; from this
        one on, while it keeps writing this often, they wait for the digest.
      '';
    };

    quietLimit = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 6;
      description = ''
        Quiet messages sent one by one within digestMinutes, at most.

        The rest wait for the digest. Dozens of small logs that are each not
        busy still add up: on the laptop at work, about 250 an hour, which
        this keeps under 40. Important records do not count against it.
      '';
    };

    digestLines = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 5;
      description = ''
        How many of a busy log's newest records a digest shows.

        Of the records it shows (digestStatuses); the rest of them are
        counted, and every important one is shown anyway.
      '';
    };

    postFileChanges = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Post file changes (fct's commands and fct-watch's changes).

        Off by default: they are not posted at all, unless a rule makes one
        important. On, they come as fileSummaryMinutes says.
      '';
    };

    postErrors = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Post every failure and warning, not just the important ones.

        Off by default: a record that failed or warned is posted only when a
        rule makes it important or urgent (security and device trouble), so
        a sync that failed or an error journald wrote is left in `matrix log`.
      '';
    };

    notifyLogins = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Post successful SSH logins with a mention.

        Off by default. Failed logins and suspicious access still notify
        according to the security rules.
      '';
    };

    loginBurstSeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 60;
      description = ''
        Seconds in which successful SSH logins from one address are one visit.

        Only the first is posted: `matrix log` alone opens one connection per
        kind, all in the same second. 0 posts every login.
      '';
    };

    fileSummaryMinutes = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 60;
      example = 1440;
      description = ''
        Minutes between the summaries of file changes; 0 sends them one by one.

        Only with postFileChanges. The records of fct (cp, mv, rm, rsync, scp, downloads, git clone)
        and of fct-watch (files any program changed) are not posted one by
        one: every this many minutes, on the clock (at the top of each hour
        for 60, at midnight for 1440), one quiet message sums them up per
        machine — how many files were created, updated, deleted and moved,
        the folders and programs with the most, the commands that ran, and
        the newest that failed or warned. Nothing is sent when nothing
        changed, and what waits survives a restart. A record a rule makes
        important is still sent at once. 0 posts them like any other log's.
      '';
    };

    backlog = lib.mkOption {
      type = lib.types.ints.positive;
      default = 200;
      description = ''
        Records of each kind read again whenever `matrix log` starts.

        That is how what a machine wrote while it was away reaches the room:
        what was posted already is recognised and skipped.
      '';
    };

    catchUpHours = lib.mkOption {
      type = lib.types.ints.positive;
      default = 24;
      description = ''
        Hours back a record may be and still be posted.

        After the bridge or a machine was away for longer, the older records
        are left in `matrix log`.
      '';
    };

    urgentCatchUpHours = lib.mkOption {
      type = lib.types.ints.positive;
      default = 168;
      description = ''
        Hours back an urgent record may be and still be posted.

        A laptop started with no network, and on the tailnet again two days
        later: its start, and any wrong password typed meanwhile, still
        notify then, with the time it happened. A week by default.
      '';
    };

    refreshMinutes = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 60;
      description = ''
        Minutes after which `matrix log` is started again anyway.

        Each log reconnects on its own. This additional refresh covers a
        reader that is still running but has stopped reporting. 0 disables it.
      '';
    };
  };

  config = lib.mkMerge [
    {
      assertions = [{
        assertion = cfg.storageWarnPercent < cfg.storageCriticalPercent;
        message = "The Matrix room storage warning must come before its critical alert.";
      }];

      # A warning, not an assertion: a host that has the bridge before its
      # password should still build.
      warnings = lib.optional (password == "") ''
        synapse.bridges.matrix is imported, but its password is empty, so it
        does not run. Put a long random password in the vault
        (openssl rand -base64 32) and set bridges.matrix.password from it in
        the host file; the bridge makes its account with it.
      '';
    }

    (lib.mkIf (password != "") {
      environment.systemPackages = [ bridgeTest ];

      systemd.tmpfiles.rules = [
        "d ${statePath} 0750 ${user} users -"
      ];

      systemd.services."matrix-server-synapse-matrix" = {
        description = "matrix log to Matrix bridge: every log of every machine in one room";
        wantedBy = [ "multi-user.target" ];
        after = [
          "docker-matrix-server-synapse.service"
          "matrix-server-synapse-matrix-user.service"
          "network-online.target"
          "matrix-ssh-link.service"
        ];
        wants = [ "network-online.target" ];

        serviceConfig = {
          # As the user: `matrix log` reaches the other machines with the
          # user's SSH key, and reads the journal as the user does.
          User = user;
          Group = "users";
          ExecStart = "${bridge}/bin/matrix-bridge";
          Restart = "always";
          # Long enough that a persistent fault cannot hammer Synapse's login
          # rate limiter into locking the account out.
          RestartSec = "120s";
        };
      };

      # The bridge logs in; it cannot create its own account.
      systemd.services."matrix-server-synapse-matrix-user" = {
        description = "Create the matrix log bridge's Matrix account";
        wantedBy = [ "multi-user.target" ];
        after = [ "docker-matrix-server-synapse.service" ];
        requires = [ "docker-matrix-server-synapse.service" ];
        before = [ "matrix-server-synapse-matrix.service" ];
        path = with pkgs; [ docker coreutils ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        script = ''
          for _ in $(seq 1 60); do
            docker exec matrix-server-synapse \
              curl -sf http://localhost:8008/_matrix/client/versions >/dev/null 2>&1 && break
            sleep 5
          done

          docker exec matrix-server-synapse register_new_matrix_user \
            -c /config/homeserver.yaml \
            -u ${lib.escapeShellArg cfg.login} \
            -p ${lib.escapeShellArg password} \
            --no-admin http://localhost:8008 2>&1 | grep -v "User ID already taken" || true
        '';
      };
    })
  ];
}
