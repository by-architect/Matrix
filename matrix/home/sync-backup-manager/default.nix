# sync-backup-manager — copies folders between machines and keeps borg backups.
#
# How it works:
#   1. pairs: each pair copies a source folder to a target with rsync, on a
#      timer ("1h") or when files change ("inotify:1h"). Either side may be
#      another machine, reached over SSH. `move` removes old files from the
#      source after copying.
#   2. backups: each backup makes a borg archive of a folder on a timer and
#      prunes old archives to `keep`.
#   3. Everything runs as the user (systemd --user). A machine that is off
#      or a drive that is not mounted is skipped with a warning, not retried
#      in a loop.
#   4. A run whose drive (requireMount) is mounted but answers with I/O
#      errors fails loudly and asks the root helper to remount it, three
#      times at most (drive-lib.nix, services.drive-recover). A drive that
#      is mounted only while used (services.drive-automount) is mounted by
#      the run's first look and kept mounted until the run ends.
#   5. Every run writes records to logPath: `matrix log sync-backup`.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/sync-backup-manager ];
# Settings:    matrix.machine.sync.pairs and .backups: the ones this machine runs, plain values in its host
#              file (every machine's are read from theirs, for `matrix sync config`)
# Commands:    matrix sync   (config, manual-sync, manual-backup, restores, drives)
{ config, pkgs, lib, hostName, ... }:
let
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
  mobile = import ../../helpers/mobile-data-helper.nix { inherit lib; };
  pause = import ../../helpers/sync-pause-helper.nix { };
  net = (import ../../helpers/network-helper.nix { }).forHost hostName;
  cfg = config.services.sync-backup-manager;
in
let
  # This host's pairs and backups come from its host file (matrix.machine.sync) through typed options, so
  # a typo fails the build. matrix reads the same list through pairsFile below.
  # Every machine's data, from its vault note host-<name> (../../helpers/host-data.nix).
  hostData = import ../../helpers/host-data.nix { };
  readHost = name: hostData.${name};

  # From extraSpecialArgs — a home-manager module has no config.networking.
  currentHost = hostName;
  currentHostData = readHost currentHost;
  # What kind of machine each one is (its battery, mobile data and sync rules) and the pairs and backups it
  # runs: matrix.machine in its host file, read without building it (matrix/helpers/machines.nix).
  machines = import ../../helpers/machines.nix { };
  machineOf = name: machines.${name} or {
    system = "nixos"; batteryExist = false; consumableNetwork = false;
    sync = { continueOnMobileData = true; continueOnBattery = true; minBatteryPercent = 0; pairs = [ ]; backups = [ ]; };
  };
  currentMachine = machineOf currentHost;

  # Who this machine belongs to. A module never reads the host file; the two
  # values this needs are the ones home-manager already knows about itself.
  userConfig = {
    userName = config.home.username;
    homeDirectory = config.home.homeDirectory;
  };

  # Explicit Home Manager overrides can also name a disabled peer.
  # Keep unknown names for the access assertions below.
  inherit (import ../../helpers/vault.nix { optional = true; }) hostEnabled;
  myPairs = builtins.filter (pair:
    builtins.all (side: !(side ? host) || hostEnabled side.host) [ pair.source pair.target ]
  ) cfg.pairs;

  # The primary group of whoever owns this machine, for --chown below. Read
  # from the account rather than hardcoded to "users", since a host is free
  # to declare a different one.
  ownerGroup = config.users.users.${userConfig.userName}.group or "users";

  # One runner per backup. Built through mkApp like everything else, so the
  # shared log format and human_bytes are available inside it.
  mkBackupScript = backup:
    let
      pauseCheck = mkPauseCheck {
        label = currentHost;
        sshPrefix = null;
        onSkip = ''
          log warn --log "skipped: $REASON"
          exit 0
        '';
      };
      powerNetworkCheck = mkBatteryCheck {
        label = currentHost;
        machine = currentMachine;
        continueOnBattery =
          if backup.continueOnBattery != null then backup.continueOnBattery
          else currentMachine.sync.continueOnBattery;
        minBatteryPercent =
          if backup.minBatteryPercent != null then backup.minBatteryPercent
          else currentMachine.sync.minBatteryPercent;
        onSkip = ''
          log warn --log "$REASON"
          exit 0
        '';
      } + mkNetworkCheck {
        label = currentHost;
        machine = currentMachine;
        override = backup.continueOnMobileData;
        onSkip = ''
          log warn --log "$REASON"
          exit 0
        '';
      };
      diskSpaceCheck = mkDiskSpaceCheck {
        label = currentHost;
        checkPath = backup.repository;
        minFreeSpaceMB = backup.minFreeSpaceMB;
        onSkip = ''
          log fail --log "$REASON"
          exit 1
        '';
      };
    in
    printer.mkApp {
      name = "sync-backup-manager-backup-${backup.name}";
      description = "Back up ${backup.source} to ${backup.repository}.";
      # gawk: mkDiskSpaceCheck's probe is `df -Pm | awk`. Without it the whole
      # runner dies on exit 127 at the free-space precheck, before borg is ever
      # reached — and the only clue in the journal is `df: write error: Broken
      # pipe`, because df gets SIGPIPE when awk turns out not to exist.
      # gnused: the battery probe reads its answer with sed, which was only on
      # PATH when the unit's inherited PATH happened to carry it.
      # systemd for the drive checks (systemd-escape, and systemctl to start
      # the remount helper); gnugrep for borg_error_summary.
      runtimeInputs = with pkgs; [ borgbackup jq coreutils openssh networkmanager gawk gnused gnugrep systemd ];
      extraLibs = [ driveLib ];
      preamble = ''
        MATRIX_LOG_HOST="${currentHost}"
        MATRIX_LOG_FILE="${cfg.logPath}"
        ${logFileCheck}
        BACKUP_NAME="${backup.name}"
        BACKUP_SOURCE="${backup.source}"
        BACKUP_REPOSITORY="${backup.repository}"
        BACKUP_COMPRESSION="${backup.compression}"
        BACKUP_ENCRYPTION="${backup.encryption}"
        BACKUP_EXCLUDES=(${lib.concatMapStringsSep " " (e: "--exclude ${lib.escapeShellArg (borgExclude backup.source e)}") backup.excludes})
        BACKUP_PRUNE=(${pruneArgs backup.keep})
        BACKUP_LOOP_TREE="${if backup.loopTree then "1" else "0"}"
        BACKUP_PASSPHRASE_FILE="${backup.passphraseFile}"
        BACKUP_REQUIRE_MOUNT="${backup.requireMount}"
      '';
      text = import ./backup-script.nix { inherit powerNetworkCheck diskSpaceCheck pauseCheck stopLib noRetryExit; };
    };

  # borg prune takes --keep-daily and friends; the option is an attrset so a
  # host writes what it means rather than remembering flag names.
  pruneArgs = keep:
    lib.concatStringsSep " " (lib.mapAttrsToList
      (period: count: "--keep-${period}=${toString count}")
      (lib.filterAttrs (_: count: count > 0) keep));

  mkBackupServiceName = backup: "matrix-sync-backup-manager-backup-${backup.name}";

  # The backup list, baked in for `sync-backup-manager backups` the same way pairs are.
  backupsFile = pkgs.writeText "sync-backup-manager-backups.json" (builtins.toJSON {
    backups = map
      (b: {
        inherit (b) name source repository interval compression encryption;
        inherit (b) keep requireMount passphraseFile;
      })
      cfg.backups;

    # name -> runner path, so `sync-backup-manager backup <name>` executes exactly what the
    # timer executes rather than reimplementing the run.
    runners = lib.listToAttrs (map
      (b: lib.nameValuePair b.name "${mkBackupScript b}/bin/sync-backup-manager-backup-${b.name}")
      cfg.backups);
  });

  # The pair list, baked into the store. `sync-backup-manager pairs` reads exactly what the
  # units were built from, so the table and the running services cannot
  # disagree about what is configured.
  pairsFile = pkgs.writeText "sync-backup-manager-pairs.json" (builtins.toJSON { pairs = myPairs; });

  # Every host's pairs and backups: what `matrix sync config` shows, and how
  # manual-sync, manual-backup and the restores find one that runs on another
  # host. This host's come from its options (a host may set them in Nix);
  # every other host's from `hosts`, with the defaults the
  # options would give them. Baked at build time on purpose: what is
  # configured is a fact of the build, readable with every other machine
  # switched off.
  pairView = p: {
    inherit (p) name source target interval;
    move = p.move or false;
    deleteTarget = p.deleteTarget or false;
    requireMount = p.requireMount or "";
  };

  backupView = b: {
    inherit (b) name source repository;
    interval = b.interval or "1d";
    keep = b.keep or { daily = 7; weekly = 4; monthly = 6; };
    requireMount = b.requireMount or "";
    passphraseFile = b.passphraseFile or "";
  };

  # How to reach a host over SSH, from its vault note. null for a host
  # without one: its configuration still shows, but nothing can be run
  # there from here.
  sshOf = host:
    if hostData ? ${host}
    then
      let h = readHost host; in
      { inherit (h.ssh) ip; port = h.ssh.port or 22; user = h.user.name; }
    else null;

  # Every machine that runs a pair or a backup, with them (matrix.machine.sync in its host file).
  runners = lib.filterAttrs (_: m: (m.sync.pairs or [ ]) != [ ] || (m.sync.backups or [ ]) != [ ]) machines;
  rsyncHosts = lib.mapAttrs (_: m: m.sync.pairs or [ ]) runners;
  backupHosts = lib.mapAttrs (_: m: m.sync.backups or [ ]) runners;

  # A host this one may not reach (matrix.machine.access in its host file)
  # shows too, with no way to run anything there.
  registryFile = pkgs.writeText "sync-backup-manager-all-hosts.json" (builtins.toJSON {
    hosts = lib.genAttrs
      (lib.unique (builtins.attrNames rsyncHosts ++ builtins.attrNames backupHosts ++ [ currentHost ]))
      (host: {
        ssh = if host == currentHost || net.canReach currentHost host then sshOf host else null;
        pairs = map pairView (if host == currentHost then myPairs else rsyncHosts.${host} or [ ]);
        backups = map backupView (if host == currentHost then cfg.backups else backupHosts.${host} or [ ]);
      });
  });

  # Every machine this flake builds that this one may reach (and this one),
  # and how to reach it: what `matrix sync pause`, `resume` and `paused` go
  # round. A NixOS machine answers through its own `matrix sync`; the phone
  # (Seraph), which has no matrix, through its pause file over SSH.
  fleetFile = pkgs.writeText "sync-backup-manager-fleet.json" (builtins.toJSON {
    hosts = lib.mapAttrs
      (_: h: {
        kind = if h.seraph then "seraph" else "nixos";
        ssh = { inherit (h) ip user; port = h.sshPort; };
      })
      (lib.filterAttrs (name: h: (h.nixos || h.seraph) && (name == currentHost || net.reachable ? ${name})) net.hosts);
  });

  # Resolve a {host?, path} side into an rsync-ready location string, plus
  # whether it's remote (so we know whether to add -e ssh and a host check).
  resolveSide = side:
    if side ? host then
      let hostData = readHost side.host; in
      {
        isRemote = true;
        ip = hostData.ssh.ip;
        port = hostData.ssh.port;
        location = "${hostData.user.name}@${hostData.ssh.ip}:${side.path}";
      }
    else
      {
        isRemote = false;
        ip = null;
        port = null;
        location = side.path;
      };

  sshKey = "/home/${(readHost currentHost).user.name}/.ssh/id_rsa";
  # BatchMode: never wait on a password or passphrase prompt nobody can
  # answer. ServerAlive*: a link that dies mid-transfer (phone leaves wifi,
  # laptop sleeps) fails in about a minute instead of hanging. A oneshot unit
  # has no start timeout, so a hung ssh used to hold the pair forever, and
  # every later timer run of it with it.
  sshCmdFor = port: "${pkgs.openssh}/bin/ssh -p ${toString port} -i ${sshKey} -o StrictHostKeyChecking=no -o ConnectTimeout=10 -o BatchMode=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=4";

  # Exit status for "skipped this run on purpose": a remote that cannot be
  # reached, a phone on battery or mobile data, a drive that is not mounted.
  # 75 is EX_TEMPFAIL, "try again later". The units list it in
  # SuccessExitStatus and RestartPreventExitStatus, so a skip is logged as a
  # warning and left to the timer, never restarted every minute.
  skipExit = 75;

  # Exit status for "the drive is broken and remounting it did not help"
  # (drive-lib.nix; 74 is EX_IOERR). A failure — the unit shows as failed and
  # the record is an alert — but listed in RestartPreventExitStatus: three
  # remounts already failed, so restarting a minute later only repeats them.
  # The timer tries again at the next interval.
  driveFaultExit = 74;

  # Exit status for "this cannot work until someone changes something": a
  # folder the syncing user may not open or write. A failure, but in
  # RestartPreventExitStatus: retrying a minute later only fails the same
  # way. mjolnir-rom-to-logos, writing to an SD card the phone's SSH did not
  # see, failed four times every 15 minutes (the start plus three quick
  # retries) and ran into systemd's start limit each time. 77 is EX_NOPERM.
  noRetryExit = 77;

  # Why a run ended before it logged a result, for both runners' EXIT trap.
  # systemd stops a unit with SIGTERM: a shutdown, a switch, someone stopping
  # it, or the kernel's out-of-memory killer having killed one of its
  # processes (systemd then stops the rest, Result=oom-kill). The trap used
  # to say "stopped with exit status 1 … the error is in the journal" for all
  # of them, and the journal held no error: on 2026-11-10 mjolnir ran out of
  # memory and mjolnir-logs-to-storage was one of the units it took down.
  #
  # stop_reason prints "oom" when this unit's cgroup counts an OOM kill,
  # "signal" when a TERM/INT/HUP stopped the script, and nothing otherwise.
  stopLib = ''
    STOP_SIGNAL=""
    trap 'STOP_SIGNAL=TERM; exit 143' TERM
    trap 'STOP_SIGNAL=INT; exit 130' INT
    trap 'STOP_SIGNAL=HUP; exit 129' HUP
    stop_reason() {
      local cg="" line kills=0
      while IFS= read -r line; do
        case "$line" in 0::*) cg="''${line#0::}" ;; esac
      done 2>/dev/null < /proc/self/cgroup || true
      if [ -n "$cg" ] && [ -r "/sys/fs/cgroup$cg/memory.events" ]; then
        while read -r key value; do
          [ "$key" = oom_kill ] && kills="$value"
        done 2>/dev/null < "/sys/fs/cgroup$cg/memory.events" || true
      fi
      if [ "''${kills:-0}" -gt 0 ] 2>/dev/null; then
        printf oom
      elif [ -n "$STOP_SIGNAL" ]; then
        printf signal
      fi
    }
  '';

  # The drive checks, shared by both runners and the CLI's `drives`.
  driveLib = import ./drive-lib.nix { };

  # log_output swallows a failed write to the log file, so a file this user
  # cannot write made every run look silent in `matrix log sync`. Checked once
  # at the start of each runner and said on stderr, which the journal keeps.
  # `[ -w ]` rather than a trial write: opening the file for writing would
  # fire an inotify event on a pair that watches the log folder.
  logFileCheck = ''
    if [ -n "''${MATRIX_LOG_FILE:-}" ]; then
      LOG_DIR="$(dirname "$MATRIX_LOG_FILE")"
      mkdir -p "$LOG_DIR" 2>/dev/null || true
      if { [ -e "$MATRIX_LOG_FILE" ] && [ ! -w "$MATRIX_LOG_FILE" ]; } \
        || { [ ! -e "$MATRIX_LOG_FILE" ] && [ ! -w "$LOG_DIR" ]; }; then
        printf '%s\n' "sync-backup-manager: cannot write the log file $MATRIX_LOG_FILE; this run's events reach the journal only" >&2
      fi
    fi
  '';

  # `matrix sync pause` (sync-pause-helper.nix): a machine the run touches is
  # paused. Checked before anything else, so a paused machine is not even
  # asked about its drives. Another machine is asked over SSH, the way the
  # probes below ask; one that does not answer counts as not paused, and
  # reaching it fails later on its own terms.
  mkPauseCheck = { label, sshPrefix, onSkip }:
    let
      paused =
        if sshPrefix == null
        then pause.check
        else ''[ "$(timeout 40 ${sshPrefix} ${lib.escapeShellArg "timeout 20 sh -c ${lib.escapeShellArg pause.probe}"} 2>/dev/null || true)" = paused ]'';
    in
    ''
      if ${paused}; then
        REASON="syncing is paused on ${label} (matrix sync resume starts it again)"
        ${onSkip}
      fi
    '';

  mkBatteryCheck =
    { label
    , sshPrefix ? null
    , machine
    , continueOnBattery
    , minBatteryPercent
    , onSkip
    }:
    let
      # Both timeouts: a probe that hangs (termux-battery-status used to wait
      # forever when the Termux:API app did not answer, and SSH keepalives kept
      # that connection open, so the oneshot sat in "activating" for hours and
      # its timer never fired again) is ended on the remote host; the local one
      # covers a host without `timeout`. Timing out is a failed probe like any
      # other: nothing to enforce.
      probe = cmd:
        if sshPrefix == null
        then "$({ ${cmd}; } 2>/dev/null || true)"
        else "$(timeout 40 ${sshPrefix} ${lib.escapeShellArg "timeout 20 sh -c ${lib.escapeShellArg cmd}"} 2>/dev/null || true)";

      # An unreadable battery still means no battery rule to enforce.
      batteryProbe =
        if machine.system == "android"
        then probe "cat /sys/class/power_supply/battery/capacity; cat /sys/class/power_supply/battery/status"
        else probe "cat /sys/class/power_supply/BAT*/capacity; cat /sys/class/power_supply/BAT*/status";
    in
    lib.optionalString machine.batteryExist ''
      BATTERY_RAW=${batteryProbe}
      if [ -n "$BATTERY_RAW" ]; then
        BATTERY_PCT="$(printf '%s' "$BATTERY_RAW" | sed -n '1p' || true)"
        BATTERY_STATUS="$(printf '%s' "$BATTERY_RAW" | sed -n '2p' || true)"
        if [ "$(printf '%s' "$BATTERY_STATUS" | tr '[:lower:]' '[:upper:]')" = "DISCHARGING" ]; then
          ${if !continueOnBattery then ''
          REASON="${label} is running on battery ($BATTERY_PCT%) and this does not run on battery power"
          ${onSkip}
          '' else lib.optionalString (minBatteryPercent > 0) ''
          if [ -n "$BATTERY_PCT" ] && [ "$BATTERY_PCT" -lt ${toString minBatteryPercent} ] 2>/dev/null; then
            REASON="${label} battery is at $BATTERY_PCT%, below the required ${toString minBatteryPercent}%"
            ${onSkip}
          fi
          ''}
        fi
      fi
    '';

  mkNetworkCheck = { machine, label, sshPrefix ? null, override, isPair ? false, onSkip }:
    let network = mobile.policy { inherit machine sshPrefix override; };
    in lib.optionalString network.active ''
      ${network.script}
      REASON=""
      case "$NETWORK_POLICY" in
        saver) REASON="Data Saver is on for ${label}" ;;
        blocked) REASON="${label} is on a restricted metered connection" ;;
        unknown) REASON="could not check the network policy for ${label}" ;;
        ${lib.optionalString (isPair && network.hasLimit) ''
        [0-9]*)
          # A pair must satisfy both ends. Keep the smaller nonzero limit.
          if (( MOBILE_LIMIT == 0 || NETWORK_POLICY < MOBILE_LIMIT )); then
            MOBILE_LIMIT=$NETWORK_POLICY
          fi ;;
        ''}
      esac
      if [ -n "$REASON" ]; then
        ${onSkip}
      fi
    '';

  # Events go to two places, and log_output writes both from one call: a
  # structured journal entry under -t matrix-sync-backup-manager, and one JSON record per
  # line appended to cfg.logPath. Nothing below calls log_output differently
  # to get the file — MATRIX_LOG_FILE in the preamble is what turns it on.
  #
  # Note the interaction with `silent` pairs further down: a pair that syncs
  # /var/log/matrix now also has sync-backup-manager's own JSON file inside its source, so
  # logging an event about that pair would append to the file it is copying.
  # That is exactly what `silent = true` already exists to prevent.

  # A disk-space floor for whatever is about to be written to, checked with
  # `df -Pm` (megabytes, no unit parsing needed). Unlike requireMount and
  # mkBatteryCheck above, a check that can't run — path not there yet,
  # `df` itself failing — still doesn't block: only a clear "yes, this is
  # genuinely below the floor" reading does. But unlike those two, being
  # below the floor is treated as a real failure here, not a routine skip:
  # `onSkip` is expected to log a failure, not a soft warning.
  #
  # `checkPath` need not exist yet (a repository or target directory that
  # hasn't been created on its first run) — this walks up to the nearest
  # existing ancestor, which is what `df` can actually answer for.
  # NOTE: the probe below shells out to `awk`, so every script this is
  # injected into must carry `gawk` in its runtimeInputs. It is not enough
  # that the systemd unit's PATH has coreutils: writeShellApplication builds
  # the PATH from runtimeInputs, and a missing awk fails the whole runner with
  # exit 127 at the precheck rather than skipping the check.
  mkDiskSpaceCheck =
    { label
    , sshPrefix ? null
    , checkPath
    , minFreeSpaceMB
    , onSkip
    }:
    let
      # `|| true` for the same reason as mkBatteryCheck's probe: a probe
      # that fails must read as "no answer", not end the run unlogged.
      run = cmd:
        if sshPrefix == null
        then "$({ ${cmd}; } 2>/dev/null || true)"
        else "$(${sshPrefix} ${lib.escapeShellArg cmd} 2>/dev/null || true)";
      probeCmd = ''
        p=${lib.escapeShellArg checkPath}
        while [ -n "$p" ] && [ "$p" != "/" ] && [ ! -d "$p" ]; do p="$(dirname "$p")"; done
        [ -d "$p" ] && df -Pm "$p" | awk 'NR==2{print $4}'
      '';
    in
    lib.optionalString (minFreeSpaceMB > 0) ''
      DISK_FREE_MB=${run (lib.removeSuffix "\n" probeCmd)}
      if [ -n "$DISK_FREE_MB" ] && [ "$DISK_FREE_MB" -lt ${toString minFreeSpaceMB} ] 2>/dev/null; then
        REASON="${label} has only ''${DISK_FREE_MB}MB free near ${checkPath}, below the required ${toString minFreeSpaceMB}MB"
        ${onSkip}
      fi
    '';

  # "move" can be: false (leave source alone), true (delete every synced
  # file immediately), or a string like "90d" (delete source files older
  # than N days, in a separate pass after every sync).
  moveValue = pair: pair.move or false;
  isImmediateMove = pair: (moveValue pair) == true;
  ageMoveDays = pair:
    let v = moveValue pair; in
    if builtins.isString v then
      lib.strings.toInt (lib.removeSuffix "d" v)
    else null;
  isAgeMove = pair: (ageMoveDays pair) != null;

  # Never age out a file --max-size left behind. find's size in bytes is
  # exact, and the comparison must also include files exactly at the limit.
  mkAgeCleanup = pair: src:
    let days = toString (ageMoveDays pair); in
    ''
      CLEANUP_SIZE=()
      if (( MOBILE_LIMIT > 0 )); then CLEANUP_SIZE=(-size "-$((MOBILE_LIMIT + 1))c"); fi
    '' + (if src.isRemote then
      let hostData = readHost pair.source.host; in
      ''
        # The trailing `true` makes the exit status ssh's own: 255 only when
        # the connection failed, never because one file would not delete.
        if REMOVED="$(${sshCmdFor hostData.ssh.port} ${hostData.user.name}@${hostData.ssh.ip} \
          "find '${pair.source.path}' -mindepth 1 -type f -mtime +${days} ''${CLEANUP_SIZE[*]} -print -delete 2>/dev/null | wc -l; \
           find '${pair.source.path}' -mindepth 1 -type d -empty -delete 2>/dev/null; true" </dev/null)"; then
          log success "removed ''${REMOVED//[^0-9]/} source file(s) older than ${days} days"
        else
          log warn "could not reach ${pair.source.host} to remove source files older than ${days} days; the next successful sync tries again"
        fi
      ''
    else
      ''
        REMOVED="$(${pkgs.findutils}/bin/find "${src.location}" -mindepth 1 -type f -mtime +${days} "''${CLEANUP_SIZE[@]}" -print -delete 2>/dev/null | wc -l || true)"
        ${pkgs.findutils}/bin/find "${src.location}" -mindepth 1 -type d -empty -delete 2>/dev/null || true
        log success "removed ''${REMOVED:-0} source file(s) older than ${days} days"
      '');

  mkSyncScript = pair:
    let
      src = resolveSide pair.source;
      dst = resolveSide pair.target;
      immediateMove = isImmediateMove pair;
      ageMove = isAgeMove pair;
      remotePort = if src.isRemote then src.port else dst.port;
      sshOpts = "-e '${sshCmdFor remotePort}'";
      # false leaves the target alone; true mirrors deletions; an integer
      # mirrors them but stops once that many entries have gone in one run.
      #
      # The limit is the guard worth having. rsync has no notion of "the
      # source looks wrong, refuse" — an empty source is a legitimate
      # instruction to empty the target. A phone whose SD card is unmounted
      # still exposes the mount point as an empty directory, so a plain
      # --delete would read that as "the user deleted everything" and mirror
      # it. --max-delete caps the blast radius at N (rsync then exits 25) but
      # does NOT roll back the deletions it already made, so pick a limit
      # below what a real day's churn looks like, not just below the tree.
      deleteTarget = pair.deleteTarget or false;
      deleteLimit = if lib.isInt deleteTarget then deleteTarget else null;
      # These units run as root — they have to, to create directories under
      # /mnt and read system files. But `-a` implies -o/-g, and for a
      # super-user receiver those mean "reproduce the SOURCE's ownership".
      # Pulling from an Android device therefore lands files in the user's
      # own home owned by an app uid like u0_a355, or by root when that name
      # does not resolve here — files the user then cannot delete. Pinning
      # the receiving side to this host's owner is what makes a root-run
      # sync produce user-owned files.
      #
      # Local targets only: on a push, rsync on the far side runs as an
      # ordinary ssh user, for whom -o is not permitted at all.
      chownFlag = lib.optional (!dst.isRemote)
        "--chown=${userConfig.userName}:${ownerGroup}";
      rsyncFlags = lib.concatStringsSep " " (
        [ "-avz" "--mkpath" "--stats" ]
        ++ map (p: "--exclude=${lib.escapeShellArg (rsyncExclude p)}") (pair.excludes or [ ])
        ++ map (p: "--exclude=${lib.escapeShellArg p}") (lib.concatMap rsyncIgnore (pair.ignore or [ ]))
        ++ lib.optional (src.isRemote || dst.isRemote) sshOpts
        ++ lib.optional immediateMove "--remove-source-files"
        ++ lib.optional (deleteTarget != false) "--delete"
        ++ lib.optional (deleteLimit != null) "--max-delete=${toString deleteLimit}"
        ++ chownFlag
      );
      # Directory pairs need a trailing slash on both sides (rsync's
      # "copy contents of" semantics); a single-file pair (isFile = true,
      # e.g. shipping one log file to a specific destination filename) must
      # NOT get one, or rsync tries to treat the file as a directory.
      isFile = pair.isFile or false;
      srcArg = if isFile then src.location else "${src.location}/";
      dstArg = if isFile then dst.location else "${dst.location}/";
      # A pair whose source (or target) IS the sync log file itself must
      # not log events about itself — doing so appends a line to the very
      # file being watched/shipped, which re-triggers its own inotify watch
      # and loops forever. silent = true skips sync_event entirely for such
      # pairs (e.g. the <host>-synclog-to-mjolnir pairs).
      silent = pair.silent or false;

      # Every host this pair touches — the local one always, plus whichever
      # side(s) name a remote host — deduplicated so naming the same host on
      # both sides only checks it once. Each becomes its own prerequisite
      # check below; a host with no battery and no metered network produces
      # no bash at all.
      hostSides = lib.unique (
        [{ name = currentHost; machine = currentMachine; sshPrefix = null; }]
        ++ lib.optional (pair.source ? host) (
          let hd = readHost pair.source.host; in
          { name = pair.source.host; machine = machineOf pair.source.host; sshPrefix = "${sshCmdFor hd.ssh.port} ${hd.user.name}@${hd.ssh.ip}"; }
        )
        ++ lib.optional (pair.target ? host) (
          let hd = readHost pair.target.host; in
          { name = pair.target.host; machine = machineOf pair.target.host; sshPrefix = "${sshCmdFor hd.ssh.port} ${hd.user.name}@${hd.ssh.ip}"; }
        )
      );

      pauseChecks = lib.concatMapStrings
        (h: mkPauseCheck {
          label = h.name;
          inherit (h) sshPrefix;
          onSkip = ''
            sync_event warn "" "" "Skipped: $REASON."
            exit ${toString skipExit}
          '';
        })
        hostSides;

      batteryChecks = lib.concatMapStrings
        (h: mkBatteryCheck {
          label = h.name;
          inherit (h) machine sshPrefix;
          continueOnBattery =
            if pair.continueOnBattery != null then pair.continueOnBattery
            else h.machine.sync.continueOnBattery;
          minBatteryPercent =
            if pair.minBatteryPercent != null then pair.minBatteryPercent
            else h.machine.sync.minBatteryPercent;
          # A skip, not a failure: one warning record, and skipExit so
          # systemd leaves it to the timer instead of restarting it.
          onSkip = ''
            sync_event warn "" "" "Skipped: $REASON. The timer will try again."
            exit ${toString skipExit}
          '';
        })
        hostSides;

      networkChecks = lib.concatMapStrings
        (h: mkNetworkCheck {
          label = h.name;
          inherit (h) machine sshPrefix;
          override = pair.continueOnMobileData;
          isPair = true;
          onSkip = "return 1";
        })
        hostSides;

      # Only the target's disk matters here — a full source disk blocks
      # nothing about reading from it. Local or over ssh, same as the
      # target side already resolved in hostSides above.
      targetSshPrefix =
        if pair.target ? host then
          let hd = readHost pair.target.host; in
          "${sshCmdFor hd.ssh.port} ${hd.user.name}@${hd.ssh.ip}"
        else null;

      diskSpaceCheck = mkDiskSpaceCheck {
        label = if pair.target ? host then pair.target.host else currentHost;
        sshPrefix = targetSshPrefix;
        checkPath = pair.target.path;
        minFreeSpaceMB = pair.minFreeSpaceMB;
        onSkip = ''
          log fail "$REASON"
          sync_event fail "" "" "$REASON"
          exit 1
        '';
      };

      # Every remote side has to answer over SSH before anything else talks
      # to it. This used to be a ping, run after the battery, network and disk
      # probes. Those ran `$(ssh …)` under `set -e`, so a phone that was off
      # or not running its SSH server ended the run with exit 255 before one
      # line was logged, and ping cannot tell "machine up" from "SSH
      # answering" anyway. Unreachable is routine for a phone or a sleeping
      # laptop: one warning, exit skipExit, and the timer tries again.
      # Anything else ssh refuses (a key that is not accepted) is a real fault
      # and fails the run.
      reachCheck = role: side:
        let hd = readHost side.host; in
        ''
          if ! REACH_OUT="$(${sshCmdFor hd.ssh.port} ${hd.user.name}@${hd.ssh.ip} true 2>&1 </dev/null)"; then
            REACH_OUT="$(printf '%s\n' "$REACH_OUT" | tr -d '\r' | tail -n 1)"
            case "$REACH_OUT" in
              *"Connection refused"*)
                sync_event warn "" "" "Skipped: the ${role} host ${side.host} (${hd.ssh.ip}) is on the network but not accepting SSH on port ${toString hd.ssh.port} — its SSH server is probably not running ($REACH_OUT). The timer will try again."
                exit ${toString skipExit}
                ;;
              *"timed out"* | *"No route to host"* | *"Network is unreachable"* | *"Host is down"* \
                | *"Could not resolve"* | *"Connection closed"* | *"Connection reset"* | *"kex_exchange_identification"*)
                sync_event warn "" "" "Skipped: the ${role} host ${side.host} (${hd.ssh.ip}) cannot be reached — it looks offline, asleep, or off the tailnet ($REACH_OUT). The timer will try again."
                exit ${toString skipExit}
                ;;
              *)
                sync_event fail "" "" "Could not use SSH to the ${role} host ${side.host} (${hd.ssh.ip}): ''${REACH_OUT:-ssh failed without a message}. Check that this host's key is accepted there."
                exit 1
                ;;
            esac
          fi
        '';

      # The drive this pair needs (requireMount), and whether the target is
      # on it: drive_rsync_flags only suits the side rsync writes to.
      driveMount = pair.requireMount or "";
      targetOnDrive = driveMount != "" && !dst.isRemote
        && (pair.target.path == driveMount || lib.hasPrefix "${driveMount}/" pair.target.path);
    in
    printer.mkApp {
      name = "sync-backup-manager-sync-${pair.name}";
      description = "Sync ${src.location} to ${dst.location}.";
      # gawk for mkDiskSpaceCheck and read_counters, gnused for the battery
      # probe — see the backup runner above. systemd for the drive checks.
      runtimeInputs = with pkgs; [ rsync openssh coreutils findutils networkmanager gawk gnused systemd ];
      extraLibs = [ driveLib ];
      # SC2016: the probes of another machine (mkPauseCheck,
      # mkNetworkCheck) send `$…` in single quotes on purpose, for that
      # machine's shell. Behind `timeout`, shellcheck does not see that they
      # go to ssh, which it otherwise allows.
      excludeShellChecks = [ "SC2016" ];
      preamble = ''
        MATRIX_LOG_HOST="${currentHost}"
        MATRIX_LOG_FILE="${cfg.logPath}"
        ${logFileCheck}
      '';
      text = ''
      # Narration goes through the same formatter as events, so everything
      # `matrix log sync` shows is one shape. First argument is the status, so
      # a line that skips a run reads as a warning rather than as progress.
      log() {
        local st="$1"; shift
        local -a alert=()
        case "$st" in success | warn | fail) OUTCOME_LOGGED=1 ;; esac
        if [ "$st" = fail ]; then alert=(--alert); fi
        log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command rsync --status "$st" --name "${pair.name}" --log "$*" "''${alert[@]}"
      }

      # The drive checks (drive-lib.nix) log through this. Straight to
      # log_output rather than through `log`: a remount that worked is not the
      # run's outcome, and `log` would count it as one. Not silenced for a
      # silent pair either — a sick drive is never routine.
      drive_log() {
        local st="$1" text="$2"; shift 2
        log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command rsync --status "$st" --name "${pair.name}" --target "$DRIVE_MOUNT" --log "$text" "$@"
      }

      # Desktop popups (log_output --alert, shown by notify.enable). A run says
      # it is running only once it has taken 30 seconds, so the many runs that
      # find nothing to copy stay quiet. It says it finished when it copied
      # something or had said it was running. A failure always says so.
      RUN_STARTED=0
      RUN_LONG=0
      RUN_T0=$SECONDS
      RUN_TIMER=""
      RUN_MARK="''${XDG_RUNTIME_DIR:-/tmp}/sync-backup-manager-${pair.name}.$$.long"
      start_long_run_timer() {
        RUN_STARTED=1
        RUN_T0=$SECONDS
        (
          sleep 30
          : >"$RUN_MARK"
          log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager \
            --command rsync --status started --name "${pair.name}" \
            --source "${src.location}" --target "${dst.location}" \
            --log "running for 30 seconds" --alert
        ) &
        RUN_TIMER=$!
      }
      stop_long_run_timer() {
        if [ -n "$RUN_TIMER" ]; then
          kill "$RUN_TIMER" 2>/dev/null || true
          wait "$RUN_TIMER" 2>/dev/null || true
          RUN_TIMER=""
        fi
        if [ -e "$RUN_MARK" ]; then
          RUN_LONG=1
          rm -f "$RUN_MARK"
        fi
      }
      # "in 45 seconds", "in 3 minutes": how long this run took so far.
      run_took() {
        local s=$((SECONDS - RUN_T0))
        if [ "$s" -lt 90 ]; then printf 'in %d seconds' "$s"; else printf 'in %d minutes' $(((s + 30) / 60)); fi
      }

      # Append one JSON line to the structured sync log. status is one of
      # started/success/fail. exception is always a plain-English sentence,
      # never a bare code — matrix sync (and anyone reading the log by hand)
      # should never have to decode a status number.
      # One log_output line per event. status is one of started/success/fail.
      # The exception is always a plain-English sentence, never a bare code —
      # nobody reading `matrix log sync` should have to decode a number.
      sync_event() {
        case "$1" in success | warn | fail) OUTCOME_LOGGED=1 ;; esac
        # A silent pair suppresses its routine traffic, not its failures.
        # Suppressing everything is how this pair spent nine restart cycles
        # exiting 23 with nothing in the journal but systemd's own "Failed to
        # start" — the log said the unit failed and never said why.
        ${lib.optionalString silent ''
        case "$1" in started | success) return 0 ;; esac
        ''}
        local -a alert=()
        local text="''${4:-}"
        case "$1" in
          fail)
            stop_long_run_timer
            alert=(--alert)
            ;;
          success | warn)
            # Only the run's own outcome (it started): a skip before the
            # start is a warning too, and says so every interval while a
            # host is away — no popup for that.
            if [ "$RUN_STARTED" = 1 ]; then
              stop_long_run_timer
              if [ "$RUN_LONG" = 1 ] || [ "''${2:-0}" -gt 0 ] 2>/dev/null; then
                alert=(--alert)
                if [ -z "$text" ]; then
                  if [ "''${2:-0}" -gt 0 ] 2>/dev/null; then
                    text="$2 file(s) copied, $(human_bytes "''${3:-0}"), $(run_took)"
                  else
                    text="nothing new to copy, $(run_took)"
                  fi
                fi
              fi
            fi
            ;;
        esac
        log_output --journal --tag matrix-sync-backup-manager \
          --service sync-backup-manager \
          --command rsync \
          --status "$1" \
          --name "${pair.name}" \
          --source "${src.location}" \
          --target "${dst.location}" \
          --total "''${2:-}" \
          --size "''${3:-}" \
          --log "$text" \
          "''${alert[@]}"
      }

      # One last record for any exit nothing below explained: a command
      # missing from PATH, or a bug like the undefined read_counters that made
      # every successful sync exit 127 for nine days without a line in the
      # log. Every expected outcome logs its own record and sets
      # OUTCOME_LOGGED, so this only speaks when nothing else did.
      OUTCOME_LOGGED=0
      ${stopLib}
      log_unexplained_exit() {
        local rc=$?
        stop_long_run_timer
        if [ "$rc" -ne 0 ] && [ "$rc" -ne ${toString skipExit} ] && [ "$OUTCOME_LOGGED" -eq 0 ]; then
          case "$(stop_reason)" in
            oom)
              sync_event fail "" "" "Stopped before it finished: this machine ran out of memory, and the kernel's out-of-memory killer ended part of this run. What was copied is kept; the timer runs it again."
              ;;
            signal)
              sync_event warn "" "" "Stopped before it finished: systemd ended it ($STOP_SIGNAL — a shutdown, a rebuild, or the unit was stopped). What was copied is kept; the timer runs it again."
              ;;
            *)
              sync_event fail "" "" "Stopped with exit status $rc before logging a result; the error is in the journal (journalctl --user -t matrix-sync-backup-manager)."
              ;;
          esac
        fi
      }
      trap log_unexplained_exit EXIT

      # Paused (matrix sync pause) on any host this pair touches: nothing at
      # all, not even the drive checks — see mkPauseCheck above.
      ${pauseChecks}

      # A side of this pair that lives on removable storage must not be
      # silently treated as an ordinary empty directory when that storage is
      # absent — see requireMount's description for why. Checked before
      # anything else, including the missing-source restore below: if the
      # drive holding one side of this pair is gone, restoring from the other
      # side would just write its contents onto the root filesystem too.
      #
      # Mounted is not enough either: a USB disk whose link dropped stays
      # mounted while every read and write fails. drive_guard (drive-lib.nix)
      # probes it, and remounts it through the root helper when this host has
      # one; three failed remounts stop the run with DRIVE_FAULT_EXIT, which
      # systemd does not restart.
      DRIVE_MOUNT=${lib.escapeShellArg driveMount}
      ${lib.optionalString (driveMount != "") ''
      DRIVE_RC=0
      drive_guard "$DRIVE_MOUNT" || DRIVE_RC=$?
      case "$DRIVE_RC" in
        0) : ;;
        1)
          sync_event warn "" "" "Skipped: ${driveMount} is not mounted — syncing now would use the root filesystem instead of the intended drive. The timer will try again."
          exit ${toString skipExit}
          ;;
        *)
          sync_event fail "" "" "Stopped: ${driveMount} does not work ($DRIVE_FAULT) and $DRIVE_TRIES_USED remount(s) did not bring it back. Nothing was synced; the timer tries again at the next interval."
          exit "$DRIVE_FAULT_EXIT"
          ;;
      esac
      ''}
      ${lib.optionalString targetOnDrive ''drive_rsync_flags "$DRIVE_MOUNT"''}

      # Reachability first — see reachCheck above. Everything after this may
      # talk to the remote side.
      ${lib.optionalString src.isRemote (reachCheck "source" pair.source)}
      ${lib.optionalString dst.isRemote (reachCheck "target" pair.target)}

      ${batteryChecks}
      MOBILE_LIMIT=0
      ${if networkChecks == "" then ''
        pair_rsync() { ${pkgs.rsync}/bin/rsync "$@"; }
      '' else ''
        network_ok() {
          MOBILE_LIMIT=0
          ${networkChecks}
        }
        if ! network_ok; then
          sync_event warn "" "" "Skipped: $REASON. The timer will try again."
          exit ${toString skipExit}
        fi
        ${import ./watch-transfer.nix { inherit pkgs skipExit; }}
      ''}
      check_interrupted() {
        if (( RSYNC_STATUS == ${toString skipExit} )); then
          sync_event warn "" "" "Stopped because the network policy changed. The timer will try again."
          exit ${toString skipExit}
        fi
      }

      # Disk space floor on the target — see mkDiskSpaceCheck above. Unlike
      # the checks above, this one is a real failure (exit 1), not a
      # routine skip.
      ${diskSpaceCheck}

      # Size only pending changes, with the same endpoints, filters and drive
      # flags as the real run. Check the combined total for loopTree too.
      MOBILE_FLAGS=()
      if (( MOBILE_LIMIT > 0 )); then MOBILE_FLAGS=("--max-size=$MOBILE_LIMIT"); fi
      check_size() {
        (( MOBILE_LIMIT > 0 )) || return 0
        local planned
        LC_ALL=C "$1" --dry-run --stats --no-human-readable --info=name0,skip2
        ${lib.optionalString (pair.loopTree or false) ''
        # An empty loop has no rsync footer and nothing to transfer.
        if [ "$1" = run_transfer ] && [ -z "$RSYNC_OUT" ] && (( RSYNC_STATUS == 0 )); then return 0; fi
        ''}
        if (( RSYNC_STATUS != 0 )) || ! planned="$(awk '
          /^Total transferred file size: [0-9]+ bytes$/ { n += $5; found=1 }
          END { if (!found) exit 1; printf "%.0f", n }
        ' <<< "$RSYNC_OUT")"; then
          printf '%s\n' "$RSYNC_OUT" >&2
          sync_event fail "" "" "Could not measure the pending sync on mobile data. Nothing was copied or removed."
          exit ${toString noRetryExit}
        fi
        if (( planned > MOBILE_LIMIT )); then
          sync_event warn "" "" "Skipped: $planned bytes to copy exceeds the mobile limit of $MOBILE_LIMIT bytes. The timer will try again."
          exit ${toString skipExit}
        fi
        if [[ "$RSYNC_OUT" == *" is over max-size"* ]]; then
          sync_event warn "" "" "Files over $MOBILE_LIMIT bytes will wait for an unmetered connection."
        fi
      }

      # A source that has vanished is the dangerous case: syncing it as-is
      # would mirror nothing over the target and destroy the surviving copy.
      # Restore instead — the target is what is left.
      ${lib.optionalString (!(src.isRemote)) ''
      if [ ! -e "${src.location}" ]; then
        # `log` rather than sync_event, on both the warning and the outcome: a
        # silent pair suppresses its routine events, but a missing source is
        # not routine, and reporting that a restore started without ever
        # saying whether it worked would be worse than saying nothing.
        log warn "source ${src.location} is missing; restoring from the target instead"
        run_restore() {
          RSYNC_STATUS=0
          RSYNC_OUT="$(pair_rsync -avz --mkpath ${lib.optionalString dst.isRemote sshOpts} "$@" \
            "${dst.location}/" "${src.location}/" 2>&1)" || RSYNC_STATUS=$?
          check_interrupted
        }
        # A partial restore would look like a complete source on the next
        # mirror and could delete the only copy of an oversized file.
        check_size run_restore
        run_restore
        if [ "$RSYNC_STATUS" -eq 0 ]; then
          log success "restored ${src.location} from ${dst.location}"
        else
          log fail "source is missing and it could not be restored from ${dst.location}: $(printf '%s' "$RSYNC_OUT" | tail -2 | tr '\n' ' ')"
        fi
        exit 0
      fi
      ''}

      # One transfer of the whole pair, into RSYNC_OUT and RSYNC_STATUS. A
      # function, so a run whose drive dropped can go again after a remount.
      #
      # DRIVE_RSYNC_FLAGS is empty unless the target is on a drive this pair
      # requires (drive_rsync_flags above): a timeout and kept partial files
      # for a slow disk, and no owners or permissions for exFAT.
      run_transfer() {
      ${if pair.loopTree or false then ''
        # loop-tree: each entry directly under the source is its own transfer
        # into a matching directory under the target, so one failing directory
        # shows up as its own line instead of being buried in an aggregate.
        #
        # dotglob for hidden entries, nullglob so an empty source is not a
        # literal "*" — both are what "every entry under this path" means.
        RSYNC_OUT=""
        RSYNC_STATUS=0
        shopt -s dotglob nullglob
        for entry in "${src.location}"/*; do
          ENTRY_NAME="$(basename "$entry")"
          # A directory entry needs the trailing slash ("copy the contents
          # of"). Without it rsync put each one inside its own name, so
          # target/a/ held a/, not a's files.
          ENTRY_SRC="$entry"
          if [ -d "$entry" ] && [ ! -L "$entry" ]; then ENTRY_SRC="$entry/"; fi
          ENTRY_OUT="$(pair_rsync ${rsyncFlags} "''${DRIVE_RSYNC_FLAGS[@]}" "''${MOBILE_FLAGS[@]}" "$@" "$ENTRY_SRC" "${dst.location}/$ENTRY_NAME" 2>&1)" || RSYNC_STATUS=$?
          check_interrupted
          RSYNC_OUT="$RSYNC_OUT$ENTRY_OUT"
        done
        shopt -u dotglob nullglob
      '' else ''
        # `|| RSYNC_STATUS=$?` rather than a bare assignment read back through
        # $?: writeShellApplication runs under `set -e`, so a failing rsync
        # aborts the script right here, and every explanation below it becomes
        # unreachable — the unit just restarts on a timer having logged nothing
        # about why. The loop branch above guards each call the same way.
        RSYNC_STATUS=0
        RSYNC_OUT="$(pair_rsync ${rsyncFlags} "''${DRIVE_RSYNC_FLAGS[@]}" "''${MOBILE_FLAGS[@]}" "$@" "${srcArg}" "${dstArg}" 2>&1)" || RSYNC_STATUS=$?
        check_interrupted
      ''}
      }

      check_size run_transfer
      sync_event started
      ${lib.optionalString (!silent) "start_long_run_timer"}

      # rsync failing because the drive dropped mid-run is the case that used
      # to pass quietly: the I/O errors came back as rsync's "some files could
      # not be transferred" and were logged as a partial sync. drive_check_
      # output only says yes when the output names a drive error AND the drive
      # fails the probe now; then it is remounted (at most DRIVE_TRIES times in
      # the whole run) and the transfer goes again, or the run stops.
      while :; do
        run_transfer
        if [ -n "$DRIVE_MOUNT" ] && [ "$RSYNC_STATUS" -ne 0 ] \
          && drive_check_output "$DRIVE_MOUNT" "$RSYNC_OUT"; then
          echo "$RSYNC_OUT" >&2
          drive_log fail "rsync stopped on a drive error: $DRIVE_FAULT" --alert
          if drive_recover "$DRIVE_MOUNT"; then
            log started "trying the transfer again after the remount"
            continue
          fi
          sync_event fail "" "" "Stopped: $DRIVE_MOUNT stopped working during the sync ($DRIVE_FAULT) and $DRIVE_TRIES_USED remount(s) did not bring it back. What was copied before that is kept; the timer tries again at the next interval."
          exit "$DRIVE_FAULT_EXIT"
        fi
        break
      done
      # Files and bytes moved, from rsync's --stats footer. A function because
      # the success branch and the partial-transfer branch below both report
      # them. On 2026-09-20 it was folded into an `if` while both calls
      # stayed, so every sync whose rsync worked then died on exit 127
      # ("read_counters: command not found") before logging success: systemd
      # reran each pair every few minutes and the "move" cleanup never ran.
      # `|| true` because grep finding no footer must not end the run under
      # `set -e`; awk adds up loop-tree runs, where every entry prints its own
      # footer, and prints 0 when there is none.
      read_counters() {
        FILES_TRANSFERRED="$(echo "$RSYNC_OUT" | ${pkgs.gnugrep}/bin/grep -oP 'Number of regular files transferred: \K[0-9.,]+' | tr -d '.,' | awk '{ n += $1 } END { print n + 0 }' || true)"
        BYTES_TRANSFERRED="$(echo "$RSYNC_OUT" | ${pkgs.gnugrep}/bin/grep -oP 'Total transferred file size: \K[0-9.,]+' | tr -d '.,' | awk '{ n += $1 } END { print n + 0 }' || true)"
        FILES_TRANSFERRED="''${FILES_TRANSFERRED:-0}"
        BYTES_TRANSFERRED="''${BYTES_TRANSFERRED:-0}"
      }

      # The source itself could not be opened, so nothing was copied. rsync
      # still exits 23 ("some files were not transferred") and prints its
      # usual footer, so this was logged as "Transferred what it could; 2
      # item(s) were skipped … This is not a failed sync", the second item
      # being the broken pipe the first one caused — for every logos pair
      # reading a folder the phone's SSH could not open. Prints rsync's reason
      # ("Permission denied") when the failing path is the source root.
      SOURCE_ROOT=${lib.escapeShellArg (lib.removeSuffix "/" pair.source.path)}
      source_root_error() {
        local line path reason re='^rsync: (\[sender\] )?(change_dir|link_stat|opendir) "(.*)" failed: (.*)$'
        while IFS= read -r line; do
          [[ $line =~ $re ]] || continue
          path="''${BASH_REMATCH[3]}"
          path="''${path%/.}"
          path="''${path%/}"
          [ "$path" = "$SOURCE_ROOT" ] || continue
          reason="''${BASH_REMATCH[4]}"
          printf '%s' "''${reason% (*)}"
          return 0
        done <<< "$RSYNC_OUT"
        return 1
      }
      SOURCE_ROOT_ERROR=""
      if [ "$RSYNC_STATUS" -ne 0 ]; then
        SOURCE_ROOT_ERROR="$(source_root_error || true)"
      fi

      if [ -n "$SOURCE_ROOT_ERROR" ]; then
        echo "$RSYNC_OUT" >&2
        SOURCE_HINT=""
        case "$SOURCE_ROOT_ERROR" in
          *"ermission denied"*) SOURCE_HINT=" ${if src.isRemote then (readHost pair.source.host).user.name else userConfig.userName} may not read it there." ;;
          *"o such file"*) SOURCE_HINT=" It does not exist there (a drive or card that is not mounted looks like this too)." ;;
        esac
        sync_event fail "" "" "Could not open the source ${pair.source.path} on ${pair.source.host or currentHost}: $SOURCE_ROOT_ERROR. Nothing was copied.$SOURCE_HINT"
        exit ${toString noRetryExit}
      elif [ "$RSYNC_STATUS" -eq 0 ]; then
        read_counters
        sync_event success "$FILES_TRANSFERRED" "$BYTES_TRANSFERRED"
        ${lib.optionalString immediateMove ''
          ${pkgs.findutils}/bin/find "${src.location}" -mindepth 1 -type d -empty -delete 2>/dev/null || true
        ''}
        ${lib.optionalString ageMove ''
          log started "removing source files older than ${toString (ageMoveDays pair)} days"
          ${mkAgeCleanup pair src}
        ''}
      elif [ "$RSYNC_STATUS" -eq 23 ] || [ "$RSYNC_STATUS" -eq 24 ]; then
        # 23 = some files could not be transferred; 24 = some vanished from
        # the source while we ran. Neither means the run failed — everything
        # else arrived. Treating them as fatal meant one file the target
        # could never accept (an exFAT card cannot store '?' in a name, and
        # the source is free to contain one) took down the whole pair on
        # every single interval, so nothing else in the tree ever got
        # through, and the fix was to hunt the filename down and hand-write
        # an exclude for it. Skip what cannot be transferred, say exactly
        # what was skipped, and let the rest of the tree sync.
        read_counters
        # Without rsync's "write error: Broken pipe": that is the connection
        # closing after another error, not a file of its own.
        SKIPPED="$(echo "$RSYNC_OUT" | ${pkgs.gnugrep}/bin/grep -E '^rsync:|^file has vanished:' | ${pkgs.gnugrep}/bin/grep -vE '^rsync: (\[[A-Za-z]+\] )?write error: Broken pipe' || true)"
        SKIPPED_COUNT=0
        while IFS= read -r line; do
          if [ -n "$line" ]; then
            SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
            # Capped so a pathologically broken target cannot flood the
            # journal with one line per file; the count below stays exact.
            if [ "$SKIPPED_COUNT" -le 20 ]; then
              log warn "skipped: $line"
            fi
          fi
        done <<< "$SKIPPED"
        if [ "$SKIPPED_COUNT" -gt 20 ]; then
          log warn "and $((SKIPPED_COUNT - 20)) more; the full rsync output is in the journal for this service"
        fi
        echo "$RSYNC_OUT" >&2
        sync_event warn "$FILES_TRANSFERRED" "$BYTES_TRANSFERRED" \
          "Transferred what it could; $SKIPPED_COUNT item(s) were skipped because the target would not accept them or they vanished mid-run. The skipped paths are logged above. This is not a failed sync — everything else is up to date."
      else
        echo "$RSYNC_OUT" >&2
        # Map rsync's raw error text to a clear, plain-English explanation —
        # never surface a bare exit code or grep match as the whole story.
        #
        # Here-strings, not `echo | grep -q`: rsync -v prints every file, and
        # grep -q stopping at the first match can kill a long echo with
        # SIGPIPE, which pipefail reports as "no match".
        FAIL_EXIT=1
        if ${pkgs.gnugrep}/bin/grep -qi "permission denied" <<< "$RSYNC_OUT"; then
          # Which side, from rsync's own role tag: the sender reads the
          # source, the receiver and generator write the target. The line
          # itself names the path ("mkdir \"/storage/…/Rom/\" failed").
          DENIED="$(${pkgs.gnugrep}/bin/grep -im1 "permission denied" <<< "$RSYNC_OUT" || true)"
          case "$DENIED" in
            *"[sender]"*) EXPLANATION="Permission denied while reading the source on ${pair.source.host or currentHost}: ''${DENIED#rsync: } — the syncing user cannot read it." ;;
            *) EXPLANATION="Permission denied while writing to the target on ${pair.target.host or currentHost}: ''${DENIED#rsync: } — check that the destination directory is owned by, or writable by, the syncing user." ;;
          esac
          # Not retried a minute later: a permission does not change by
          # itself. The timer tries again at the next interval.
          FAIL_EXIT=${toString noRetryExit}
        elif ${pkgs.gnugrep}/bin/grep -qi "connection refused" <<< "$RSYNC_OUT"; then
          EXPLANATION="Connection refused — the remote host is reachable on the network but nothing is listening on the SSH port (its SSH daemon is likely not running)."
        elif ${pkgs.gnugrep}/bin/grep -qi "no route to host\|host is unreachable" <<< "$RSYNC_OUT"; then
          EXPLANATION="No route to the remote host — it appears to be offline or unreachable on the network."
        elif ${pkgs.gnugrep}/bin/grep -qi "no space left" <<< "$RSYNC_OUT"; then
          EXPLANATION="No space left on the target device — free up disk space and this sync will succeed on its next retry."
        elif ${pkgs.gnugrep}/bin/grep -qi "connection timed out" <<< "$RSYNC_OUT"; then
          EXPLANATION="Connection to the remote host timed out — it may be offline, asleep, or unreachable on the network right now."
        elif ${pkgs.gnugrep}/bin/grep -qi "mkstemp.*operation not permitted" <<< "$RSYNC_OUT"; then
          EXPLANATION="A filename couldn't be created on the target filesystem (Operation not permitted) — this usually means a filename contains a character the target filesystem doesn't allow (e.g. '?' on Android/FAT storage)."
        elif ${pkgs.gnugrep}/bin/grep -qi "max-delete" <<< "$RSYNC_OUT"; then
          EXPLANATION="More target files were due for deletion than this pair's deleteTarget limit allows, so rsync stopped deleting partway and failed the run. Check that the source still has its contents — a source that has gone empty or unmounted looks identical to one whose files were genuinely deleted."
        elif [ "$RSYNC_STATUS" -eq 30 ] || ${pkgs.gnugrep}/bin/grep -qi "timeout in data send/receive" <<< "$RSYNC_OUT"; then
          EXPLANATION="Nothing moved for 10 minutes, so rsync gave up (its --timeout): the drive or the connection stopped answering. What was copied is kept; the next run continues from there."
        elif ${pkgs.gnugrep}/bin/grep -qi "input/output error" <<< "$RSYNC_OUT"; then
          EXPLANATION="A read or write failed with an I/O error — a failing disk or a dropped connection. ''${DRIVE_MOUNT:+The drive check finds $DRIVE_MOUNT working, so it was probably the other side. }The paths are in the journal for this service."
        elif ${pkgs.gnugrep}/bin/grep -qi "some files/attrs were not transferred" <<< "$RSYNC_OUT"; then
          EXPLANATION="Most files transferred, but one or more individual files failed (see the full rsync output in the journal for this service) — often a per-file filesystem restriction on the target rather than a total failure."
        else
          EXPLANATION="rsync exited with status $RSYNC_STATUS — see journalctl for this service for the full error output."
        fi
        sync_event fail "" "" "$EXPLANATION"
        exit "$FAIL_EXIT"
      fi
      '';
    };

  # Retry spacing scales with how often the job runs: a pair that syncs hourly
  # retries every 4 minutes, one that runs daily every 96. Retrying every
  # minute regardless would hammer a daily job pointlessly, and waiting a full
  # interval would leave an hourly one stale for an hour.
  #
  # systemd time spans, so parse the ones actually used here. Anything that
  # does not parse falls back to a minute, which is the no-interval default.
  spanSeconds = span:
    let parts = builtins.match "([0-9]+)([a-z]+)" span; in
    if parts == null then null
    else
      let
        count = lib.toInt (builtins.elemAt parts 0);
        unit = builtins.elemAt parts 1;
      in
      if unit == "s" || unit == "sec" then count
      else if unit == "m" || unit == "min" then count * 60
      else if unit == "h" || unit == "hour" then count * 3600
      else if unit == "d" || unit == "day" then count * 86400
      else null;

  retrySeconds = interval:
    let seconds = spanSeconds (lib.removePrefix "inotify:" interval); in
    if seconds == null then 60 else lib.max 60 (seconds / 15);

  retrySecondsFor = interval: toString (retrySeconds interval);

  # How many quick retries a failed run gets before systemd stops restarting
  # it and the next attempt is the timer's. With no limit, a oneshot that
  # failed on every run restarted forever: mjolnir-rom-to-logos 1394 times,
  # once a minute, while the phone was away.
  quickRetries = 3;

  # The window those retries are counted in: long enough to hold the failed
  # start and every retry, short enough to be over before the timer fires
  # again. A window still open then would refuse the timer's start too, and
  # skip a whole interval.
  startLimitFor = interval:
    let
      span = spanSeconds (lib.removePrefix "inotify:" interval);
      window = (quickRetries + 2) * retrySeconds interval;
    in
    {
      StartLimitBurst = quickRetries + 1;
      StartLimitIntervalSec = "${toString (if span == null then window else lib.min window (span / 2))}s";
    };

  # Exclude patterns, written the same way for both engines.
  #
  # A leading "./" means "relative to the source root", which is how a person
  # naturally writes it — "./.cache" is the .cache directly under the source,
  # not every .cache anywhere below it. rsync spells that as a leading slash;
  # borg matches the full stored path, so it needs the source prepended.
  # Anything without "./" matches at any depth in both.
  rsyncExclude = pattern:
    if lib.hasPrefix "./" pattern
    then "/" + lib.removePrefix "./" pattern
    else pattern;

  # A pair's ignore patterns, written as Syncthing writes them (a leading "/"
  # is the pair's root, "**" any number of folders), become rsync excludes.
  # rsync reads them almost alike; the one difference is that its "/**/" needs
  # at least one folder in between, so "/**/.git" would miss the .git at the
  # root. Each pattern with "/**/" also goes in with that part as "/".
  rsyncIgnore = pattern:
    let parts = builtins.split "/\\*\\*/" pattern; in
    [ pattern ]
    ++ lib.optional (builtins.length parts > 1)
      (lib.head parts + "/" + lib.concatStringsSep "/**/" (lib.filter builtins.isString (lib.drop 1 parts)));

  borgExclude = source: pattern:
    if lib.hasPrefix "./" pattern
    then source + "/" + lib.removePrefix "./" pattern
    else pattern;

  mkServiceName = pair: "matrix-sync-backup-manager-sync-${pair.name}";
  mkWatchServiceName = pair: "matrix-sync-backup-manager-watch-${pair.name}";

  # "inotify:<fallback>" is only meaningful when the source is local to this
  # host — nothing to watch when source lives on a remote host. Falls back
  # to a plain interval string in every other case.
  wantsInotify = pair: lib.hasPrefix "inotify:" pair.interval;
  sourceIsLocal = pair: !(pair.source ? host);
  usesInotify = pair: wantsInotify pair && sourceIsLocal pair;
  fallbackInterval = pair: lib.removePrefix "inotify:" pair.interval;
  effectiveInterval = pair: if wantsInotify pair then fallbackInterval pair else pair.interval;

  # Persistent watcher: runs inotifywait against the local source and runs
  # the pair's sync once per burst of changes. If inotifywait itself can't
  # start (tool missing, watch limit hit, path not there yet) or stops, the
  # script exits non-zero and systemd restarts it with a growing delay (see
  # the watch unit below). The fallback timer (on the plain sync unit) keeps
  # the pair syncing on a schedule meanwhile.
  mkWatchScript = pair:
    let
      src = resolveSide pair.source;
      syncScript = mkSyncScript pair;
      interval = fallbackInterval pair;
      silent = pair.silent or false;
    in
    printer.mkApp {
      name = "sync-backup-manager-watch-${pair.name}";
      description = "Watch ${src.location} and sync on change.";
      runtimeInputs = with pkgs; [ inotify-tools coreutils ];
      # The same log file as the pair's own runs. The watcher's lines (it
      # started, it could not, a sync it ran failed) reached the journal only,
      # so `matrix log sync` never showed a watcher dying.
      preamble = ''
        MATRIX_LOG_HOST="${currentHost}"
        MATRIX_LOG_FILE="${cfg.logPath}"
        ${logFileCheck}
      '';
      text = ''
      log() {
        local st="$1"; shift
        local -a file_args=()
        ${lib.optionalString silent ''
        # A silent pair keeps its routine lines out of the log file it ships.
        case "$st" in started | success) file_args=(--file "") ;; esac
        ''}
        log_output --journal "''${file_args[@]}" --tag matrix-sync-backup-manager --service sync-backup-manager --command rsync --status "$st" --name "${pair.name}" --log "$*"
      }

      log started "watching ${src.location}"

      # inotifywait through process substitution, on a descriptor of our own.
      # It was a coproc, and bash unsets a coproc's array and PID the moment
      # the process exits, so reading from a dead inotifywait failed on
      # `set -u` instead of saying what happened.
      exec {EVENTS}< <(exec ${pkgs.inotify-tools}/bin/inotifywait -m -r \
        -e close_write -e moved_to -e delete -e create \
        --format '%w%f' \
        "${src.location}" 2>&1)
      WATCH_PID=$!

      # inotifywait prints "Setting up watches." and then, once every
      # directory under the source is watched, "Watches established."
      # Neither is a change. The first used to be read as one: the watcher ran
      # a sync before it watched anything, and under `set -e` a sync that
      # failed took the watcher down with it — three times, and then the start
      # limit kept it down. A big tree takes a while to walk, so this waits up
      # to two minutes; inotifywait exiting (bad path, watch limit) ends the
      # wait at once.
      STARTED=0
      STARTUP_OUT=""
      for _ in $(seq 1 120); do
        RC=0
        read -r -t 1 -u "$EVENTS" line || RC=$?
        if [ "$RC" -eq 0 ]; then
          case "$line" in
            *"Watches established"*) STARTED=1; break ;;
            *"Setting up watches"*) : ;;
            *) STARTUP_OUT="$line" ;;
          esac
        elif [ "$RC" -le 128 ]; then
          # End of input, not a timeout: inotifywait has exited.
          break
        fi
      done

      if [ "$STARTED" -ne 1 ]; then
        log warn "inotify did not start''${STARTUP_OUT:+ ($STARTUP_OUT)}; the ${interval} timer still syncs this pair"
        kill "$WATCH_PID" 2>/dev/null || true
        exit 1
      fi

      log started "inotify watch started"

      # One sync per burst of changes, not one per change: copying a hundred
      # photos is hundreds of events, and one run after the last covers them
      # all. A burst ends after 5 quiet seconds, or 60 at most, so a tree that
      # never stops changing still syncs.
      #
      # The sync runs here rather than through its unit, so the unit's start
      # limit never counts watcher runs: a busy afternoon of edits would
      # otherwise use up the retries meant for real failures and leave the
      # pair refusing to start. `|| SYNC_STATUS=$?`: a failed sync logs its
      # own reason, and the watcher keeps watching instead of dying with it.
      #
      # Changes to the log file itself are not changes to sync. The watcher
      # and the sync both write it, so a pair whose source holds it would
      # otherwise set itself off forever. A line that is not a path is
      # inotifywait talking (say, the watch limit reached under a new
      # directory), worth a warning: changes there go unseen until the timer.
      while read -r -u "$EVENTS" changed; do
        CHANGED=0
        DEADLINE=$((SECONDS + 60))
        while :; do
          case "$changed" in
            "$MATRIX_LOG_FILE") : ;;
            /*) CHANGED=1 ;;
            *) [ -z "$changed" ] || log warn "inotifywait: $changed" ;;
          esac
          [ "$SECONDS" -lt "$DEADLINE" ] || break
          read -r -t 5 -u "$EVENTS" changed || break
        done
        [ "$CHANGED" -eq 1 ] || continue

        SYNC_STATUS=0
        ${syncScript}/bin/sync-backup-manager-sync-${pair.name} || SYNC_STATUS=$?
        case "$SYNC_STATUS" in
          0 | ${toString skipExit}) : ;;
          *) log warn "the sync this change started exited $SYNC_STATUS (its reason is logged above); still watching" ;;
        esac
      done

      # inotifywait only stops by itself when something is wrong, such as the
      # source being removed or unmounted. Exit non-zero so systemd restarts
      # the watcher; the timer keeps syncing in the meantime.
      log warn "inotifywait stopped watching ${src.location}; restarting the watcher (the ${interval} timer still syncs this pair)"
      exit 1
      '';
    };

in
{
  options.services.sync-backup-manager = {
    # Read-only: set by this module, consumed by matrix, never written by a
    # host. It exists so matrix can dispatch to this CLI without rebuilding it
    # — the derivation is constructed once, here, where its inputs live.
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "The built CLI, dispatched to by `matrix sync`.";
    };

    logPath = lib.mkOption {
      type = lib.types.str;
      default = "${userConfig.homeDirectory}/.local/share/matrix/${hostName}-sync_backup_logs.json";
      defaultText = lib.literalExpression ''"~/.local/share/matrix/''${hostName}-sync_backup_logs.json"'';
      description = ''
        File every sync-backup-manager event is appended to, one JSON record per line.

        This is the log `matrix log sync` reads once the path is listed in
        `services.matrix.logPaths`. The journal still gets the
        same events under `-t matrix-sync-backup-manager`; the file is what survives
        journald's retention and what ships to another host as a plain file.
      '';
    };

    notify.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Show desktop popups for the backups and syncs of every machine.

        A user service follows `matrix log sync-backup --watch --alerts --notify`
        and dms shows what it marks: a run still going after 30 seconds, a
        run that copied files or saved new data, and every failure. Runs
        that find nothing to do stay quiet. Needs a desktop and `matrix`.
      '';
    };

    pairs = lib.mkOption {
      default = currentMachine.sync.pairs or [ ];
      defaultText = lib.literalExpression "matrix.machine.sync.pairs in this machine's host file";
      description = ''
        Folders to copy from a source to a target. Taken from this machine's host file (matrix.machine.sync.pairs).

        Only the pairs this host runs: a host listing a pair *is* the
        statement that it runs it.
      '';
      example = lib.literalExpression ''
        [
          {
            name = "photos-to-server";
            source = { path = "/home/me/Pictures"; };
            target = { host = "mjolnir"; path = "/srv/pictures"; };
            interval = "1h";
          }
        ]
      '';
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Pair name — becomes the unit name and appears in `matrix log sync`.";
          };
          source = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            description = "{ path } locally, or { host, path } for a remote source.";
          };
          target = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            description = "{ path } locally, or { host, path } for a remote target.";
          };
          interval = lib.mkOption {
            type = lib.types.str;
            description = ''
              How often to sync — a systemd time span, or "inotify:<fallback>"
              to sync on change with that span as the fallback timer. inotify
              only applies when the source is local to this host.
            '';
          };
          move = lib.mkOption {
            type = lib.types.either lib.types.bool lib.types.str;
            default = false;
            description = ''
              false leaves the source alone, true deletes every synced file
              immediately, and "30d" deletes source files older than that in
              a pass after each sync.
            '';
          };
          deleteTarget = lib.mkOption {
            type = lib.types.either lib.types.bool lib.types.int;
            default = false;
            description = ''
              Delete files in the target that no longer exist in the source,
              making the pair a true mirror rather than an accumulating copy.

              false leaves them alone, true deletes them, and an integer
              deletes at most that many per run — rsync stops deleting and
              fails the run once the limit is reached. Prefer the integer for
              anything pulled off removable or network storage: an unmounted
              SD card looks exactly like a source whose files were all
              deleted, and without a limit that is mirrored faithfully.

              Excluded paths are never deleted, so a pair can mirror
              deletions and still keep target-only files by excluding them.
            '';
            example = 500;
          };
          requireMount = lib.mkOption {
            type = lib.types.str;
            default = "";
            example = "/mnt/local-storage";
            description = ''
              A path that must be a mount point before this pair will sync.

              Set it whenever the local side of the pair lives on removable
              or external storage. Without it, an absent drive looks exactly
              like an ordinary empty directory on the root filesystem: rsync
              copies the whole source into it in place of the real target, or
              — with `deleteTarget` set — reads the missing drive as "the
              user deleted everything" and mirrors that deletion instead of
              refusing to run.

              A drive mounted only while used (services.drive-automount) is
              mounted by the run itself and kept mounted until it ends.
            '';
          };
          continueOnBattery = lib.mkOption {
            type = lib.types.nullOr lib.types.bool;
            default = null;
            description = ''
              Override, for this pair only, whether a host involved in it may
              run while discharging. null (the default) defers to whichever
              host it is — its own `sync.continueOnBattery` in
              its host file's matrix.machine — so most pairs never need to set
              this at all. Only applies to a host whose `batteryExist` is
              true; a host with no battery is never checked.
            '';
          };
          minBatteryPercent = lib.mkOption {
            type = lib.types.nullOr lib.types.int;
            default = null;
            description = ''
              Override, for this pair only, the charge level below which a
              discharging host refuses to run it. null defers to that host's
              own `sync.minBatteryPercent`. Ignored for a host that is
              plugged in, and for one whose `batteryExist` is false.
            '';
          };
          continueOnMobileData = lib.mkOption {
            type = lib.types.nullOr lib.types.bool;
            default = null;
            description = ''
              Override, for this pair only, whether a host involved in it may
              run over a mobile/metered connection. null defers to that
              host's own `sync.continueOnMobileData`. Only applies to a host
              whose `consumableNetwork` is true.
            '';
          };
          minFreeSpaceMB = lib.mkOption {
            type = lib.types.int;
            default = 1024;
            description = ''
              Refuse to sync if the target's filesystem has less than this
              much free space, in megabytes. Checked against the nearest
              existing ancestor of `target.path`, local or over ssh as
              needed. 0 disables the check for this pair.

              Unlike requireMount and the battery/network checks, being
              below this floor is logged as a real failure, not a routine
              skip — running out of disk mid-write is an error worth
              knowing about, not an expected condition like a phone being
              offline.
            '';
          };
          isFile = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Set when the pair is a single file rather than a directory.
              Directory pairs need a trailing slash on both sides for rsync's
              "copy the contents of" semantics; a file pair must not get one
              or rsync treats it as a directory.
            '';
          };
          loopTree = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Sync each entry directly under `source` — hidden ones included —
              as its own transfer into a matching directory under `target`,
              instead of one transfer of the whole tree.

              One log line per entry rather than one for everything, so a
              single failing directory is visible instead of being buried in
              a run that reports one aggregate result.
            '';
          };

          excludes = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = ''
              Patterns not to sync. A leading "./" anchors to the source root
              — "./.cache" is the one directly under the source, not every
              .cache below it — and anything else matches at any depth.

              Written the same way as a backup's excludes, and translated to
              whichever syntax rsync or borg wants.
            '';
            example = lib.literalExpression ''[ "./.cache" "./build/*.o" "*.tmp" ]'';
          };

          ignore = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = ''
              Patterns not to sync, written as in Syncthing's ignore list
              (matrix.machine.syncthing): a leading "/" is the pair's
              root, "*" any name, "**" any number of folders (none too), and
              a pattern without "/" matches at any depth. Syncthing's "!",
              "(?i)" and "(?d)" prefixes are not understood.

              Not with a move after some days ("15d"): that deletes old
              source files without looking at these, ignored ones too.
            '';
            example = lib.literalExpression ''[ "/**/.git" "/*/branches" "*.tmp" ]'';
          };

          silent = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Skip logging for this pair. Needed only where the pair ships a
              log file that sync-backup-manager itself writes to — logging the sync would
              append to the very file being watched and loop forever.
            '';
          };
        };
      });
    };

    backups = lib.mkOption {
      default = currentMachine.sync.backups or [ ];
      defaultText = lib.literalExpression "matrix.machine.sync.backups in this machine's host file";
      description = ''
        Borg backups with history. Taken from this machine's host file (matrix.machine.sync.backups).

        Distinct from `pairs`: a pair is a mirror
        that always looks like its source, while a backup keeps history you
        can restore an earlier version from.

        Each backup gets a systemd unit and a timer, initialises its own
        repository on first run, and prunes to `keep` after each archive.
      '';
      example = lib.literalExpression ''
        [
          {
            name = "documents";
            source = "/home/me/Documents";
            repository = "/srv/backup/documents";
            interval = "1d";
            keep = { daily = 7; weekly = 4; monthly = 6; };
          }
        ]
      '';
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Backup name — the unit name, and the archive prefix.";
          };
          source = lib.mkOption {
            type = lib.types.str;
            description = "Directory to back up.";
          };
          repository = lib.mkOption {
            type = lib.types.str;
            description = ''
              Borg repository path. Local, or `ssh://user@host/path` for a
              remote one — borg handles the transport either way.
            '';
          };
          interval = lib.mkOption {
            type = lib.types.str;
            default = "1d";
            description = "How often to run, as a systemd time span.";
          };
          keep = lib.mkOption {
            type = lib.types.attrsOf lib.types.int;
            default = { daily = 7; weekly = 4; monthly = 6; };
            description = ''
              How many archives to keep per period, passed to `borg prune` as
              --keep-<period>. Any period borg understands works: hourly,
              daily, weekly, monthly, yearly. Set one to 0 to drop it.

              Pruning runs as part of each backup rather than on its own
              timer, so it cannot drift out of step with what it is trimming.
            '';
          };
          compression = lib.mkOption {
            type = lib.types.str;
            default = "zstd";
            description = "Borg compression, e.g. \"zstd\", \"lz4\", \"none\".";
          };
          encryption = lib.mkOption {
            type = lib.types.str;
            default = "none";
            description = ''
              Borg encryption mode used when the repository is created.
              "none" needs no key management; "repokey" and friends need
              `passphraseFile` set.
            '';
          };
          requireMount = lib.mkOption {
            type = lib.types.str;
            default = "";
            example = "/mnt/local-storage";
            description = ''
              A path that must be a mount point before this backup will run.

              Set it whenever the repository lives on removable or external
              storage. Without it, an absent drive is indistinguishable from
              a first run: the mount point is a bare directory on the root
              filesystem, borg initialises a fresh empty repository there,
              and the next run copies the entire source onto the system disk
              while the real archives sit on a drive nobody noticed was gone.

              A drive mounted only while used (services.drive-automount) is
              mounted by the run itself and kept mounted until it ends.
            '';
          };
          continueOnBattery = lib.mkOption {
            type = lib.types.nullOr lib.types.bool;
            default = null;
            description = ''
              Override, for this backup only, whether this host may run it
              while discharging. null defers to this host's own
              `sync.continueOnBattery` (matrix.machine in its host file). Only
              applies when this host's `batteryExist` is true.
            '';
          };
          minBatteryPercent = lib.mkOption {
            type = lib.types.nullOr lib.types.int;
            default = null;
            description = ''
              Override, for this backup only, the charge level below which a
              discharging host refuses to run it. null defers to this host's
              own `sync.minBatteryPercent`. Ignored while plugged in, and
              when this host's `batteryExist` is false.
            '';
          };
          continueOnMobileData = lib.mkOption {
            type = lib.types.nullOr lib.types.bool;
            default = null;
            description = ''
              Override, for this backup only, whether this host may run it
              over a mobile/metered connection. null defers to this host's
              own `sync.continueOnMobileData`. Only applies when this host's
              `consumableNetwork` is true.
            '';
          };
          minFreeSpaceMB = lib.mkOption {
            type = lib.types.int;
            default = 1024;
            description = ''
              Refuse to run if the repository's filesystem has less than
              this much free space, in megabytes. Checked against the
              nearest existing ancestor of `repository` — always local,
              since a remote ssh:// repository's disk isn't this host's to
              check. 0 disables the check for this backup.

              Unlike requireMount, being below this floor is logged as a
              real failure, not skipped silently — see the pairs option of
              the same name for the reasoning.
            '';
          };
          passphraseFile = lib.mkOption {
            type = lib.types.str;
            default = "";
            description = ''
              File holding the repository passphrase, read at run time. Left
              empty for an unencrypted repository.

              A path rather than the passphrase itself: an option value would
              land in the world-readable Nix store.
            '';
          };
          loopTree = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              One archive per entry directly under `source` — hidden ones
              included — instead of a single archive of the whole tree.

              They share the one repository, so deduplication still works
              across them and `keep` applies per entry rather than across the
              lot. Worth it when the entries are independent: restoring one
              project should not mean extracting every project.
            '';
          };

          excludes = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = ''
              Patterns not to back up. A leading "./" anchors to the source
              root — "./.cache" is the one directly under the source, not
              every .cache below it — and anything else matches at any depth.

              Written the same way as a pair's excludes.
            '';
            example = lib.literalExpression ''[ "./node_modules" "./build/*.o" "*.tmp" ]'';
          };
        };
      });
    };

    fallbackDelay = lib.mkOption {
      type = lib.types.str;
      default = "2min";
      description = "How long after boot the first scheduled sync runs.";
    };

    backupRetryDelay = lib.mkOption {
      type = lib.types.str;
      default = "1min";
      description = ''
        How long to wait before retrying a failed backup. Retried rather than
        left until the next interval, because the usual cause — a target that
        was not mounted or reachable yet — clears on its own within minutes.
      '';
    };

    retryDelay = lib.mkOption {
      type = lib.types.str;
      default = "10s";
      description = "How long to wait before retrying a failed sync.";
    };
  };

  config = {
    # The move after some days deletes old source files by age alone; an
    # ignored file would go from the source without ever being copied.
    assertions = map
      (pair: {
        assertion = !(isAgeMove pair && (pair.ignore or [ ]) != [ ]);
        message = "sync-backup-manager: pair ${pair.name} has both ignore and move = \"${toString (moveValue pair)}\"; the move would delete ignored files without copying them.";
      })
      myPairs
    # A pair runs here and reaches its other side from here: only a machine
    # this one may reach (matrix.machine.access in its host file). A pair with
    # a test phone is run by a main machine, never by the phone.
    ++ lib.concatMap
      (pair: map
        (host: {
          assertion = host == currentHost || net.canReach currentHost host;
          message = "sync-backup-manager: pair ${pair.name} (matrix.machine.sync.pairs in hosts/${currentHost}/default.nix) reaches ${host}, which ${currentHost} may not reach (matrix.machine.access in its host file). Give the pair to a machine that may: in its host file's matrix.machine.sync.pairs.";
        })
        (lib.unique (lib.concatMap (side: lib.optional (side ? host) side.host) [ pair.source pair.target ])))
      myPairs;

    # The CLI is still its own binary — that is what carries its runtimeInputs
    # and the baked pairs/backups registries — but it is no longer on PATH.
    # `matrix sync` is the only way in, so every action in the repo is reached
    # from one command. See matrix/system/matrix.
    services.sync-backup-manager.package = printer.mkApp {
        name = "sync-backup-manager";
        displayName = "matrix sync";
        description = "Copies between machines (sync pairs) and borg backups, on every host.";
        usage = "matrix sync <command>";

        help = [
          {
            section = "See what is set up";
            items = [
              { action = "config"; desc = "Every host's sync pairs and backups, as configured"; }
              { action = "pairs"; desc = "This host's sync pairs"; }
              { action = "backups [--archives]"; desc = "This host's backups; --archives also counts each one's archives"; }
              { action = "list <backup>"; desc = "Archives in a backup's repository, newest first (any host's)"; }
              { action = "drives [--recover]"; desc = "The drives this host's pairs and backups need: mounted, and answering?"; }
            ];
          }
          {
            section = "Run now";
            items = [
              { action = "manual-sync [<pair>]"; desc = "Pick a sync pair, from any host, and run it now"; }
              { action = "manual-backup [<backup>]"; desc = "Pick a backup, from any host, with its archives, and run it now"; }
              { action = "backup <backup>"; desc = "The same as manual-backup <backup>"; }
            ];
          }
          {
            section = "Pause";
            items = [
              { action = "pause [<host>…]"; desc = "Stop every sync (pairs, backups, Syncthing, git-sync, vdirsyncer) on every machine, or those named"; }
              { action = "resume [<host>…]"; desc = "Start them again"; }
              { action = "paused [<host>…]"; desc = "Which machines are paused, since when and from where"; }
            ];
          }
          {
            section = "Restore";
            items = [
              { action = "restore-backup [<backup> [<archive>]]"; desc = "Pick a backup and an archive, and put it back where it came from"; }
              { action = "restore-sync [<pair>]"; desc = "Pick a sync pair and copy its target back over its source"; }
              { action = "restore <backup> <archive>"; desc = "restore-backup without questions, for scripts"; }
              { action = "restore-pair <pair>"; desc = "restore-sync without questions, for scripts"; }
            ];
          }
          {
            section = "Logs";
            items = [
              { action = "matrix log sync-backup"; desc = "Every run's records, from every host"; }
              { action = "this host only"; desc = "journalctl --user -t matrix-sync-backup-manager"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "--json"; desc = "Machine-readable output (config, pairs, backups, list, drives)"; }
              { action = "-y, --yes"; desc = "On restore-backup and restore-sync: do not ask before overwriting"; }
              { action = "-h, --help"; desc = "This screen; after a command, that command's"; }
            ];
          }
        ];

        # The commands with more to say than their one line. Every other one
        # still answers -h, from its line above.
        topics = [
          {
            name = "config";
            description = "Every host's sync pairs and backups, as they are configured.";
            usage = "matrix sync config [--json]";
            help = [{
              section = "Notes";
              items = [
                { action = "every host"; desc = "Read from every machine's host file (matrix.machine.sync) at build time, so it answers with the other machines off"; }
                { action = "this host"; desc = "Its own come from its options, which may override those lists"; }
                { action = "move"; desc = "no, immediate (source files removed once copied), or \"30d old\""; }
                { action = "delete"; desc = "Whether files gone from the source are deleted from the target too"; }
                { action = "drive"; desc = "requireMount: the drive it will not run without"; }
              ];
            }];
          }
          {
            name = "pause";
            description = "Stop every sync on every machine, or on the machines named, until resume.";
            usage = "matrix sync pause [<host>…] [--json]";
            help = [{
              section = "Notes";
              items = [
                { action = "what stops"; desc = "Pairs, backups, git-sync and vdirsyncer skip their runs; Syncthing stops"; }
                { action = "running now"; desc = "Pairs and backups running are stopped; their next run picks up what is left"; }
                { action = "a pair"; desc = "Skips while any machine it touches is paused, whichever machine runs it"; }
                { action = "the phone"; desc = "Its Syncthing guard pauses every device within seconds; it runs no pairs itself"; }
                { action = "lasts"; desc = "Through rebuilds and restarts: ~/.local/state/matrix/sync-paused on each machine"; }
                { action = "a machine off"; desc = "Cannot be told and says so; pause it again once it is on"; }
              ];
            }];
          }
          {
            name = "resume";
            description = "Start every sync again on every machine, or on the machines named.";
            usage = "matrix sync resume [<host>…] [--json]";
            help = [{
              section = "Notes";
              items = [
                { action = "Syncthing"; desc = "Starts again at once (the phone's within seconds)"; }
                { action = "pairs, backups"; desc = "Each at its next time; matrix sync manual-sync runs one now"; }
              ];
            }];
          }
          {
            name = "manual-sync";
            description = "Run one sync pair now, on the host that runs it.";
            usage = "matrix sync manual-sync [<pair> | <host>:<pair>]";
            help = [{
              section = "Notes";
              items = [
                { action = "no pair"; desc = "A numbered list of every host's pairs to pick from"; }
                { action = "this host"; desc = "Starts the pair's own unit and shows its records until it ends"; }
                { action = "another host"; desc = "Does the same there, over SSH"; }
                { action = "already running"; desc = "Follows that run rather than starting a second one"; }
                { action = "Ctrl+C"; desc = "Stops watching; the run carries on"; }
              ];
            }];
          }
          {
            name = "manual-backup";
            description = "Run one backup now, on the host that runs it.";
            usage = "matrix sync manual-backup [<backup> | <host>:<backup>]";
            help = [{
              section = "Notes";
              items = [
                { action = "no backup"; desc = "Every host's backups, each with how many archives it has and the newest"; }
                { action = "archives"; desc = "Read from each repository, on its own host; a sleeping disk takes a moment"; }
                { action = "this host"; desc = "Starts the backup's own unit and shows its records until it ends"; }
                { action = "another host"; desc = "Does the same there, over SSH"; }
                { action = "Ctrl+C"; desc = "Stops watching; the run carries on"; }
              ];
            }];
          }
          {
            name = "restore-backup";
            description = "Put one archive of a backup back where it came from.";
            usage = "matrix sync restore-backup [<backup> [<archive>]] [--yes]";
            help = [{
              section = "Notes";
              items = [
                { action = "overwrites"; desc = "Files the archive holds replace what is on disk now"; }
                { action = "no backup"; desc = "Pick one from every host's; then pick an archive, newest first"; }
                { action = "another host"; desc = "Restored on that host, over SSH: its repository, its files"; }
                { action = "while it runs"; desc = "The backup's units, and any backup running, are paused"; }
                { action = "--yes"; desc = "No question before overwriting"; }
              ];
            }];
          }
          {
            name = "restore-sync";
            description = "Copy a sync pair's target back over its source.";
            usage = "matrix sync restore-sync [<pair>] [--yes]";
            help = [{
              section = "Notes";
              items = [
                { action = "overwrites"; desc = "Files in the source are replaced by the target's copies"; }
                { action = "no pair"; desc = "Pick one from every host's"; }
                { action = "another host"; desc = "Restored on that host, over SSH"; }
                { action = "while it runs"; desc = "The pair's units are paused"; }
                { action = "--yes"; desc = "No question before overwriting"; }
              ];
            }];
          }
          {
            name = "drives";
            description = "Check the drives this host's pairs and backups need, and bring one back.";
            usage = "matrix sync drives [--recover] [--json]";
            help = [{
              section = "Notes";
              items = [
                { action = "the check"; desc = "Mounted, the folder reads, a small file writes, reads back and goes"; }
                { action = "--recover"; desc = "Remount a broken one, up to 3 tries, through matrix-drive-remount@"; }
                { action = "remount"; desc = "Needs services.drive-recover listing the drive"; }
                { action = "auto-mount"; desc = "A drive mounted only while used (services.drive-automount): the check mounts it, and it unmounts after that long idle"; }
                { action = "the runs"; desc = "Make the same check before writing, and the same remounts, and keep the drive mounted until they end"; }
                { action = "exit status"; desc = "Non-zero while any drive is not working"; }
              ];
            }];
          }
        ];

        paths = [
          { name = "pairs"; path = pairsFile; desc = "This host's declared pairs, generated from its options"; }
          { name = "backups"; path = backupsFile; desc = "This host's declared backups"; }
          { name = "every host"; path = registryFile; desc = "Every host's pairs and backups, and how to reach each host"; }
          { name = "pairs from"; path = "hosts/<machine>/default.nix (matrix.machine.sync.pairs)"; desc = "services.sync-backup-manager.pairs"; }
          { name = "backups from"; path = "hosts/<machine>/default.nix (matrix.machine.sync.backups)"; desc = "services.sync-backup-manager.backups"; }
          { name = "log"; path = cfg.logPath; desc = "Every run's records, one JSON object per line"; }
          { name = "paused"; path = "~/${pause.file}"; desc = "On a paused machine: when, and from which machine"; }
        ];

        # openssh for the commands that run on another host; util-linux for
        # the drive checks (findmnt, mountpoint); systemd for the units.
        runtimeInputs = with pkgs; [ jq coreutils borgbackup rsync systemd openssh util-linux gnugrep gawk ];
        extraLibs = [ driveLib ];

        preamble = ''
          MATRIX_LOG_HOST="${currentHost}"
          MATRIX_LOG_FILE="${cfg.logPath}"
          SYNC_HOST="''${SERAPH_HOST_OVERRIDE:-${currentHost}}"
          SERAPH_PAIRS="''${SERAPH_PAIRS_OVERRIDE:-${pairsFile}}"
          SERAPH_BACKUPS="''${SERAPH_BACKUPS_OVERRIDE:-${backupsFile}}"
          SERAPH_REGISTRY="''${SERAPH_REGISTRY_OVERRIDE:-${registryFile}}"
          SYNC_FLEET="''${SYNC_FLEET_OVERRIDE:-${fleetFile}}"
          SYNC_PAUSE_FILE="${pause.file}"
        '';

        text = import ./sync-backup-manager-script.nix { };
    };

    home.packages = with pkgs; [ rsync inotify-tools jq ];



    # These are systemd --user units, so they carry systemd's own section
    # names (Unit/Service/Install) rather than NixOS's lowercase aliases —
    # home-manager passes them through to the unit file verbatim.
    #
    # The oneshot sync service exists for every pair: it is the only unit for
    # plain-interval pairs, and the fallback the timer triggers for inotify
    # pairs too.
    systemd.user.services = builtins.listToAttrs (
      (map
        (pair: {
          name = mkServiceName pair;
          value = {
            Unit = {
              Description = "sync-backup-manager sync: ${pair.name}";
              # A timer owns when this runs, so an activation must not also
              # start it. home-manager's sd-switch restarts changed units and
              # waits for oneshots, so editing any pair's options would turn
              # the next switch into a hostage of a full sync — tens of
              # minutes for a first transfer off a phone, with activation
              # stalled behind it. `keep` is sd-switch's equivalent of the
              # NixOS restartIfChanged = false this replaces: the new unit
              # file still lands, and the timer picks it up on its next fire.
              X-SwitchMethod = "keep-old";
              # Bounded retries — see startLimitFor.
              inherit (startLimitFor pair.interval) StartLimitBurst StartLimitIntervalSec;
            };
            Service = {
              Type = "oneshot";
              ExecStart = "${mkSyncScript pair}/bin/sync-backup-manager-sync-${pair.name}";
              # What `matrix log sync` selects on. Set explicitly because
              # journalctl -u cannot match user units from outside the user
              # session, while -t matches the record either way.
              SyslogIdentifier = "matrix-sync-backup-manager";
              # A real failure gets a few quick retries (the start limit
              # above), then waits for the timer.
              Restart = "on-failure";
              RestartSec = "${retrySecondsFor pair.interval}s";
              # A skip (remote unreachable, on battery or mobile data, drive
              # not mounted) is logged as a warning and is not a failure:
              # never restarted, and the unit does not sit in "failed".
              SuccessExitStatus = skipExit;
              # A drive that three remounts could not bring back is a
              # failure (the unit shows as failed), but restarting it a
              # minute later would only repeat the remounts; the timer tries
              # again at the next interval.
              # Nor one that cannot work until someone changes something
              # (noRetryExit: a folder the user may not open or write).
              RestartPreventExitStatus = "${toString skipExit} ${toString driveFaultExit} ${toString noRetryExit}";
            };
          };
        })
        myPairs)
      ++ (map
        (pair: {
          name = mkWatchServiceName pair;
          value = {
            Unit = {
              Description = "sync-backup-manager inotify watch: ${pair.name}";
              # No start limit. The watcher has no timer to bring it back, so
              # a limit hit at boot (a source not mounted yet) left it dead
              # until the next login. The growing delay below bounds the rate
              # instead. Unit-level, not Service: systemd rejects it there.
              StartLimitIntervalSec = 0;
            };
            Service = {
              Type = "simple";
              ExecStart = "${mkWatchScript pair}/bin/sync-backup-manager-watch-${pair.name}";
              SyslogIdentifier = "matrix-sync-backup-manager";
              Restart = "on-failure";
              # retryDelay at first, growing to 15 minutes over eight restarts.
              RestartSec = cfg.retryDelay;
              RestartSteps = 8;
              RestartMaxDelaySec = "15min";
            };
            # default.target, not multi-user.target: the user manager's
            # equivalent. Reached at login, or at boot for a lingering user —
            # which every host here enables, so the watcher runs without
            # anyone having to log in.
            Install.WantedBy = [ "default.target" ];
          };
        })
        (builtins.filter usesInotify myPairs))
      ++ (map
        (backup: {
          name = mkBackupServiceName backup;
          value = {
            Unit = {
              Description = "sync-backup-manager backup: ${backup.name}";
              # Same as the sync units above, and more so: a borg run over a
              # multi-hundred-gigabyte repository would block activation for
              # as long as it takes.
              X-SwitchMethod = "keep-old";
              # A few quick retries, then the timer — see startLimitFor. This
              # was StartLimitBurst = 0 (no limit), so a backup whose drive was
              # gone retried every few minutes for as long as it stayed gone.
              inherit (startLimitFor backup.interval) StartLimitBurst StartLimitIntervalSec;
            };
            Service = {
              Type = "oneshot";
              ExecStart = "${mkBackupScript backup}/bin/sync-backup-manager-backup-${backup.name}";
              SyslogIdentifier = "matrix-sync-backup-manager";
              # Retry rather than waiting a whole interval. A backup that
              # fails at 03:00 because the target was not mounted should not
              # leave the machine unbacked-up until 03:00 tomorrow.
              Restart = "on-failure";
              RestartSec = "${retrySecondsFor backup.interval}s";
              # Except when the drive is broken and three remounts did not
              # fix it (drive-lib.nix), or the run cannot work until someone
              # changes something (noRetryExit): those wait for the timer.
              RestartPreventExitStatus = "${toString driveFaultExit} ${toString noRetryExit}";
            };
          };
        })
        cfg.backups)
      # The popups (notify.enable). `matrix log` reads every machine over
      # SSH, so mjolnir's runs show here too; it waits for a machine that is
      # away, and comes back by itself if it stops.
      ++ lib.optional cfg.notify.enable {
        name = "matrix-sync-backup-notify";
        value = {
          Unit = {
            Description = "Desktop popups for backup and sync runs, on every machine";
            After = [ "graphical-session.target" ];
          };
          Service = {
            # --watch: a live tail. Without it `matrix log` shows the history
            # once and exits, and this service would restart every 30 seconds.
            ExecStart = "/run/current-system/sw/bin/matrix log sync-backup --watch --alerts --notify";
            Restart = "always";
            RestartSec = 30;
          };
          Install.WantedBy = [ "default.target" ];
        };
      }
    );

    # Every pair gets a timer at its effective interval: the only trigger for
    # plain-interval pairs, and the fallback for inotify pairs — it keeps
    # running regardless, so if the watcher above ever stops (StartLimitBurst
    # exhausted, crash loop, etc.) the pair still syncs on a schedule.
    systemd.user.timers = builtins.listToAttrs (
      (map
        (backup: {
          name = mkBackupServiceName backup;
          value = {
            Unit.Description = "Timer for sync-backup-manager backup: ${backup.name}";
            Timer = {
              OnBootSec = cfg.fallbackDelay;
              OnUnitActiveSec = backup.interval;
              # Backups are not urgent to the minute, and firing every one at
              # the same instant on a shared repository is how you get lock
              # contention.
              RandomizedDelaySec = "5min";
              Persistent = true;
            };
            Install.WantedBy = [ "timers.target" ];
          };
        })
        cfg.backups)
      ++ (map
        (pair: {
          name = mkServiceName pair;
          value = {
            Unit.Description = "Timer for sync-backup-manager sync: ${pair.name}";
            Timer = {
              OnBootSec = cfg.fallbackDelay;
              OnUnitActiveSec = effectiveInterval pair;
            };
            Install.WantedBy = [ "timers.target" ];
          };
        })
        myPairs));

    # Nothing else is needed: Install.WantedBy above wires what must start
    # on login, and the timers own everything else.
  };
}
