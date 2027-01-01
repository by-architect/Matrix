# matrix — the `matrix` command, which checks every machine at once.
#
# How it works:
#   1. `matrix` shows every host's services, devices and logs over SSH, what
#      is running now and what ran before, and health checks
#      (`matrix --help`; every command answers -h). `matrix sync` and
#      `matrix security` run those tools; `matrix voice` sends one machine's
#      sound to others (the snapcast module).
#   2. What it needs from Nix (hosts, log paths, pinned versions,
#      secret expiry dates) is built here and baked into the command.
#   3. matrix-logger (logger.enable) runs as root and copies chosen journal
#      logs into JSON files, so `matrix log <name>` can read them too.
#   4. The script is several files, read in this order: common-script.nix
#      (hosts, SSH), log-script.nix, status-script.nix, health-script.nix,
#      health-android-script.nix, voice-script.nix, build-script.nix, matrix-script.nix (the
#      other views and the dispatcher). health-android-probe.sh and
#      voice-android.sh are not part of it: each is sent to a phone over SSH
#      and runs there (`matrix health check-android`, `matrix voice`).
#   5. `matrix monitor` (monitor.enable, on by default) is the live screen:
#      a Rust program in ./monitor, handed the same host list and log paths.
#      Every machine runs its own agent (`matrix monitor --agent`, over SSH),
#      so each one with it built shows in full.
#   6. The security update timer runs `matrix security-update` as the main
#      user. It shares the build worker and its log with manual commands.
#   7. With cleanAbovePercent set, the main user runs `matrix clean` once
#      when the system disk goes above that percentage.
#   8. `matrix-copy` copies standard input here and on trusted peers with
#      an available clipboard. It uses the same SSH names as matrix/home/ssh.
#      Common clipboard commands also send their copies through matrix-copy.
#
# Use it:      import it in a host: imports = [ …/matrix/system/matrix ];
# Settings:    logs: each machine's named logs and logger targets, matrix.machine.logs in its host file
#              (this one's fill logPaths and logger.targets; every machine's are read from theirs)
{ config, pkgs, lib, ... }:

let
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;
  cfg = config.services.matrix;
  hostName = config.networking.hostName;

  # Make the sudo wrapper and the user's tools available before login.
  jobPath = [
    "/run/wrappers"
    "/etc/profiles/per-user/${net.self.user}"
    "${net.self.home}/.nix-profile"
    "/run/current-system/sw"
  ];

  # Every machine's data, from its vault note host-<name> (../../helpers/host-data.nix).
  hostData = import ../../helpers/host-data.nix { };
  # What kind of machine each one is: matrix.machine in its host file (../../helpers/machines.nix).
  machines = import ../../helpers/machines.nix { };
  # This machine and every machine it may reach (its
  # matrix.machine.access: a machine that reaches all watches the test phones
  # too, a test phone none), but none on the open internet ("public": true,
  # like osiris): matrix watches and logs into the trusted machines only, the
  # ones network-helper lists in `hosts`.
  watched = name: (name == hostName && net.hosts ? ${name}) || net.reachable ? ${name};
  watchedHosts = builtins.filter watched (builtins.attrNames hostData);

  # This host's own data. The logger's directory default lives under the
  # user's home, and a NixOS module cannot ask home-manager where that is:
  # the machine's vault note has its user.
  hostConfig = hostData.${config.networking.hostName};

  readDevice = name:
    let deviceConfig = hostData.${name};
    in {
      inherit (deviceConfig) hostName ssh;
      userName = deviceConfig.user.name;
      # "android" for a phone: `matrix monitor` gives it the Android agent,
      # and `matrix health check-android` checks it (matrix.machine.system in
      # its host file: "nixos", "android" or "nix").
      system = (machines.${deviceConfig.hostName} or { system = "nixos"; }).system;
      # Its MagicDNS name, <name>.<tailnet>.ts.net: the name the phone's apps
      # use for a PC, which check-android has the phone look up.
      dns = (net.hosts.${deviceConfig.hostName} or { dns = deviceConfig.hostName; }).dns;
      # What it may reach (matrix.machine.access in its host file), and the machines it may reach:
      # check-android asks a phone to reach only those, and `matrix voice`
      # sends sound only where the speaker may reach the source.
      access = (net.hosts.${deviceConfig.hostName} or { access = [ ]; }).access;
      reaches = lib.filter (other: net.canReach deviceConfig.hostName other) (lib.attrNames net.hosts);
    };

  # Systemd queries skip phones. Use the same inventory as the flake.
  allHosts = map readDevice (builtins.filter (hn: machines.${hn}.system != "android") watchedHosts);

  # Every device with a vault note, NixOS-managed or not — used for the
  # plain SSH-reachability check, which works identically for logos.
  allDevices = map readDevice watchedHosts;

  hostsJson = pkgs.writeText "matrix-hosts.json" (builtins.toJSON allHosts);
  devicesJson = pkgs.writeText "matrix-devices.json" (builtins.toJSON allDevices);

  # Explicit targets can include a public host excluded from monitoring.
  # Keep only the connection details the command needs.
  buildTargets = pkgs.writeText "matrix-build-targets.json" (builtins.toJSON
    (lib.mapAttrs (name: device: {
      inherit (device.ssh) ip;
      port = device.ssh.port or 22;
      user = device.user.name;
      system = machines.${name}.system;
      adbPort = device.adb.port or null;
    }) (lib.filterAttrs (name: _: net.canReach hostName name) hostData)));

  # Only the system build, switch and cleanup run as root. Pin the checkout,
  # host and commands in the Nix store so the caller cannot supply arguments.
  matrixCheckout = "${net.self.home}/Matrix";
  buildLock = "/run/matrix-build.lock";
  dockerLock = (import ../../../modules/server/openshell/load-image.nix { inherit pkgs; }).lock;
  cleanActions = [ "clean" "clean-deep" "clean-preview" "clean-preview-deep" "clean-report" ];
  systemJob = pkgs.writeShellScript "matrix-system-${hostName}" ''
    set -euo pipefail
    export PATH=/run/current-system/sw/bin
    cd /
    [[ $# == 1 ]] || exit 2
    # Without this, a stopped Docker cleanup would go on to the next command.
    trap 'exit 130' INT
    # Only root can write here. The link also keeps the result from cleanup.
    built=/run/matrix-build
    unit=nixos-rebuild-switch-to-configuration.service
    lock=/run/nixos/switch-to-configuration.lock
    show_jobs() {
      echo "Current systemd jobs on ${hostName} (running services can hold up activation)" >&2
      timeout 10s systemctl list-jobs --no-legend --no-pager >&2 || true
    }
    defer() {
      echo "Deferring cleanup on ${hostName}. $1" >&2
      exit 75
    }
    # Build preparation runs inside the worker's shared build lock. Routine
    # and deep cleanup need exclusive access. Reports and previews take no locks.
    case "$1" in
      clean | clean-deep)
        exec 6<${buildLock}
        flock -n 6 || defer "A Matrix build or update is running."
        ;;
      build | switch | prepare)
        exec 6<${buildLock}
        flock -sn 6 || { echo "Matrix cleanup is running. Retry when it finishes." >&2; exit 75; }
        ;;
    esac
    # An older worker can leave a transient service running. Direct NixOS
    # switches take the lock themselves. Cleanup must hold it, not probe it.
    if [[ $1 == clean || $1 == clean-deep || $1 == prepare ]]; then
      state="$(systemctl show --property=ActiveState --value "$unit")"
      [[ $state == inactive || $state == failed ]] || defer "$unit is $state."
      exec 4>>${dockerLock}
      flock -n 4 || defer "A Docker image import or cleanup is running."
      mkdir -p "''${lock%/*}"
      exec 5>>"$lock"
      flock -n 5 || defer "NixOS activation is running."
    elif [[ $1 == build || $1 == switch ]]; then
      # Release the probe before switch-to-configuration takes its own lock.
      state="$(systemctl show --property=ActiveState --value "$unit")"
      if [[ $state != inactive && $state != failed ]] ||
         { [[ -e $lock ]] && ! flock -n "$lock" true; }; then
        echo "Another NixOS installation is running. Wait for it to finish before rebuilding." >&2
        echo "Check systemctl status $unit and systemctl list-jobs on this host." >&2
        show_jobs
        exit 1
      fi
    fi
    case "$1" in
      # Separate steps, so matrix build --stop can end a build and still
      # leave a system that has started changing alone.
      build)
        mkdir -p -m 0700 "$built"
        cd "$built"
        rm -f result
        exec nixos-rebuild build --flake ${lib.escapeShellArg "${matrixCheckout}#${hostName}"} --impure
        ;;
      switch)
        if ! system="$(readlink -e "$built/result")"; then
          echo "No finished build to switch to." >&2
          exit 1
        fi
        # The private worker already survives disconnects. Keep activation
        # in its terminal so --stop-force reaches it as well as nixos-rebuild.
        export NIXOS_REBUILD_NO_SYSTEMD_RUN=1
        # Keep the switch in the foreground for Ctrl+C. Stop the progress
        # reporter and its sleep together, including on an interrupted switch.
        (
          trap 'kill "$timer" 2>/dev/null || true; wait "$timer" 2>/dev/null || true; exit 0' TERM
          while true; do
            sleep 30 & timer=$!
            wait "$timer"
            echo "Still waiting for NixOS activation."
            show_jobs
          done
        ) &
        reporter=$!
        trap 'kill "$reporter" 2>/dev/null || true; wait "$reporter" || true' EXIT
        rc=0
        nixos-rebuild switch --store-path "$system" || rc=$?
        kill "$reporter" 2>/dev/null || true
        wait "$reporter" || true
        trap - EXIT
        if (( rc != 0 )); then
          echo "NixOS activation failed (exit $rc)." >&2
          show_jobs
          exit "$rc"
        fi

        # Check the new generation, even if the old one had no project shells.
        image=matrix-project-shell-image.service
        if [[ -f $system/etc/systemd/system/$image ]]; then
          echo "NixOS activation finished. Preparing project sessions with $image."
          timeout --foreground -k 10s 32m systemctl start "$image" || rc=$?
          if (( rc != 0 )); then
            # systemctl normally returns 1 for any failed oneshot. Recover
            # the loader's own status only for a normal process exit.
            result="$(timeout 10s systemctl show -p Result --value "$image" || true)"
            if [[ $result == timeout || $rc == 124 ]]; then
              echo "$image timed out." >&2
              rc=124
            elif [[ $result == exit-code ]]; then
              status="$(timeout 10s systemctl show -p ExecMainStatus --value "$image" || true)"
              if [[ $status =~ ^[1-9][0-9]*$ ]] && (( status <= 255 )); then rc=$status; fi
            fi
            echo "$image failed after activation (exit $rc). Check journalctl -u $image." >&2
            timeout 10s journalctl -b --no-pager -n 30 -u "$image" >&2 || true
            exit "$rc"
          fi
        fi
        ;;
      prepare)
        exec nix-collect-garbage
        ;;
      ${builtins.concatStringsSep " | " cleanActions})
        ${builtins.readFile ./clean.sh}
        # Keep the user's generation cleanup under the same locks as the system pass.
        if [[ $1 == clean-deep ]]; then
          runuser -u ${lib.escapeShellArg net.self.user} -- nix-collect-garbage --delete-older-than 30d
        fi
        ;;
      *) exit 2 ;;
    esac
  '';

  # Use the timer's source even if ~/Matrix still tracks an older repository.
  # Hosts without a matching timer keep using the checkout's own upstream.
  mainRepo = lib.findFirst
    (repo: repo.path == matrixCheckout && repo.branch == "main")
    null (homeCfg.git-sync.repos or [ ]);
  buildWorker = pkgs.writeShellApplication {
    name = "matrix-build-worker";
    runtimeInputs = with pkgs; [ android-tools coreutils findutils git gnugrep openssh util-linux jq ];
    runtimeEnv.MATRIX_SYSTEM_JOB = "${systemJob}";
    runtimeEnv.MATRIX_BUILD_LOCK = buildLock;
    runtimeEnv.MATRIX_MIN_BUILD_GIB = toString cfg.minBuildFreeGiB;
    runtimeEnv.MATRIX_BUILD_REPO = if mainRepo == null then "" else mainRepo.url;
    runtimeEnv.MATRIX_SECURITY_CHECK = lib.getExe securityCheck;
    runtimeEnv.MATRIX_RUNNING_LOCK = "${../../../flake.lock}";
    runtimeEnv.MATRIX_CONFIG_NIX_PATH = "nixpkgs=${pkgs.path}";
    text = builtins.readFile ./build-worker.sh;
  };

  securityCheck = pkgs.writeShellApplication {
    name = "matrix-security-check";
    runtimeInputs = with pkgs; [ nix vulnix curl ];
    text = ''
      exec ${pkgs.python3}/bin/python3 -I -u ${./security-check.py} "$@"
    '';
  };

  # The service CLIs matrix dispatches to. Each is built by its own module,
  # where its runtimeInputs and baked registries live; matrix only needs the
  # path. An empty string means the host does not import that module, which
  # the script reports rather than failing with "command not found".
  #
  # storage-manager is deliberately NOT here. It stays its own `sm` command.
  subCli = svc: bin:
    if config.services ? ${svc}
    then "${config.services.${svc}.package}/bin/${bin}"
    else "";

  # sync-backup-manager is a home-manager service, so its options hang off
  # home-manager.users.<name> rather than the NixOS config root. matrix itself
  # is a system CLI and still fronts it: the command you type does not change
  # just because the units moved from the system manager to the user one.
  homeCfg = config.home-manager.users.${net.self.user}.services or { };
  homeSubCli = svc: bin:
    if homeCfg ? ${svc}
    then "${homeCfg.${svc}.package}/bin/${bin}"
    else "";

  syncCli = homeSubCli "sync-backup-manager" "sync-backup-manager";

  # The live screen and the agent every machine runs for it (./monitor).
  monitorPkg = pkgs.callPackage ./monitor/package.nix { };
  monitorBin = if cfg.monitor.enable then "${monitorPkg}/bin/matrix-monitor" else "";

  # Every app a phone's config can install, by package, with the name its
  # module gives it (`com.aurora.store   # Aurora Store`), so the monitor
  # names a phone's apps the way the config does, not by package.
  androidAppsJson =
    let
      dir = ../../../modules/android/apps;
      apps = builtins.attrNames (lib.filterAttrs (_: type: type == "directory") (builtins.readDir dir));
      lines = lib.concatMap (app: lib.splitString "\n" (builtins.readFile (dir + "/${app}/default.nix"))) apps;
      entry = line:
        let m = builtins.match "[[:space:]]+([a-z][a-zA-Z0-9_]*([.][a-zA-Z0-9_]+)+)[[:space:]]+#[[:space:]]+(.+)" line;
        in lib.optional (m != null) { name = builtins.elemAt m 0; value = builtins.elemAt m 2; };
    in
    pkgs.writeText "matrix-android-apps.json" (builtins.toJSON (builtins.listToAttrs (lib.concatMap entry lines)));

  # `matrix voice` (./voice-script.nix): this host's part, from its snapcast
  # module; a host without the module answers that it cannot take part.
  voice = import ../../helpers/voice-helper.nix { };
  snapcast = config.services.snapcast or null;
  voiceJson = pkgs.writeText "matrix-voice.json" (builtins.toJSON {
    enabled = snapcast != null;
    port = if snapcast != null then snapcast.port else 1704;
    sink = if snapcast != null then snapcast.awaySink else "matrix-voice";
    localNetworks = if snapcast != null then snapcast.localNetworks else [ ];
    ignorePlayers = if snapcast != null then snapcast.ignorePlayers else [ ];
    withoutMpd = lib.filter (name: machines.${name}.system == "android" && !voice.hasMpd name) watchedHosts;
    inherit (voice) dir unit phonePort mpdPort;
  });

  # What `matrix voice` runs on a phone, sent over SSH (it has no matrix).
  voiceAndroid = pkgs.writeTextFile {
    name = "voice-android.sh";
    text = builtins.readFile ./voice-android.sh;
    checkPhase = "${pkgs.shellcheck}/bin/shellcheck --shell=bash \"$target\"";
  };

  # host:port of the DPI proxy, for `matrix health` to try Discord through it;
  # empty when this host runs none.
  dpiProxy =
    let p = config.services.dpi-proxy;
    in if config.services ? dpi-proxy then "${p.listen}:${toString p.port}" else "";
  securityCli = subCli "security-manager" "security-manager";
  shellCli = subCli "openshell" "matrix-shell";

  # storage-watch reads how full every disk is; `matrix health` asks it, so
  # the check and the log agree on what "low" is.
  storageCli = subCli "storage-watch" "storage-watch";

  # The VPN (matrix/system/openvpn) and Tor (matrix/system/tor) are system
  # *apps* rather than services, so their options hang off programs. Same
  # contract either way: the module publishes its built CLI as `package`, and
  # matrix only needs the path.
  vpnCli =
    if config.programs ? matrix-vpn
    then "${config.programs.matrix-vpn.package}/bin/matrix-vpn"
    else "";
  torCli =
    if config.programs ? matrix-tor
    then "${config.programs.matrix-tor.package}/bin/matrix-tor"
    else "";

  # The same contract for Miracast (modules/system/apps/miracast), an app too.
  miracastCli =
    if config.programs ? miracast
    then "${config.programs.miracast.package}/bin/miracast"
    else "";
  # ---------------------------------------------------------------------------
  # Registries for `matrix health check-*`
  #
  # Each of these answers a question the running host cannot answer for itself,
  # because the answer lives in the flake rather than on the disk: what version
  # was pinned, who was declared to own a path, which containers exist. They
  # are baked at build time for the same reason the host registry
  # is — a check that re-derived them at runtime could disagree with what was
  # actually built.
  # ---------------------------------------------------------------------------

  # What this host has pinned, and where it came from. Flake inputs carry their
  # locked revision and lock date; container images carry their tag. Both are
  # things that go stale silently, which is the whole point of checking them.
  flakeLock = builtins.fromJSON (builtins.readFile ../../../flake.lock);

  # The flake's own inputs only: the root node's, by the name flake.nix gives
  # them. The inputs of those inputs (flake-compat, a second nixpkgs) are
  # pinned by the flakes that use them and move when their parent does; this
  # repo cannot update one on its own, so a stale one was a failure nobody
  # could act on. An input that `follows` another has no node of its own.
  lockedInputs = lib.concatLists (lib.mapAttrsToList
    (name: nodeName:
      let node = if builtins.isString nodeName then flakeLock.nodes.${nodeName} or { } else { }; in
      lib.optional ((node.locked or { }) ? rev) {
        inherit name;
        kind = "flake-input";
        # A git input locks a ref; a github input locks owner/repo. Report
        # whichever it has rather than inventing a uniform shape that fits
        # neither.
        source =
          let l = node.locked or { }; in
          if l ? owner then "${l.owner}/${l.repo}"
          else l.url or (l.ref or "?");
        ref = (node.locked.ref or node.original.ref or "");
        rev = builtins.substring 0 10 (node.locked.rev or "");
        lastModified = toString (node.locked.lastModified or 0);
        type = node.locked.type or "";
      })
    (flakeLock.nodes.root.inputs or { }));

  # Every container image this host runs, with the tag it is pinned to. A
  # floating tag (:latest, :release) cannot be compared by version at all,
  # which is itself worth reporting.
  containerImages = lib.mapAttrsToList
    (name: c: {
      inherit name;
      kind = "container-image";
      source = c.image;
      ref = lib.last (lib.splitString ":" c.image);
      rev = "";
      lastModified = "0";
      type = "oci";
    })
    (config.virtualisation.oci-containers.containers or { });

  versionsJson = pkgs.writeText "matrix-versions.json"
    (builtins.toJSON (lockedInputs ++ containerImages));

  # --- what expires, and when -------------------------------------------------
  #
  # Every key and password item of the vault has an expiry field: a date,
  # "never" or "unknown" (matrix/helpers/vault.nix: vault.expiries, with
  # how to renew it, generate: `matrix vault create-key <item>`). `matrix health
  # check-secrets` counts the days down from this.
  #
  # Names and dates only. The keys themselves must never reach this file: it is
  # a /nix/store path, and /nix/store is world-readable.
  vaultCopy = import ../../helpers/vault.nix { optional = true; };
  secretExpiryJson = pkgs.writeText "matrix-secret-expiry.json" (builtins.toJSON
    (map (e: { inherit (e) name expire; generate = e.generate or ""; }) vaultCopy.expiries));


  # Who this host declared should own what, from the tmpfiles rules the
  # modules generated. check-path-permissions compares the declaration against
  # what is actually on disk — a path that drifted from its rule is the thing
  # that breaks a container three weeks later with a permission error nobody
  # connects to the rebuild that caused it.
  #
  # Only `d`/`D`/`z`/`Z` rules carry an owner worth checking; `a+` sets an ACL
  # and is reported separately because a plain stat cannot verify it.
  tmpfilesOwnership =
    let
      # A tmpfiles rule may quote a path that contains no spaces anyway
      # ('/var/cache/tuigreet'), and the quotes are part of the field, not of
      # the path. Strip them or every check against that path looks up a file
      # whose name really does begin with an apostrophe.
      unquote = x: lib.removeSuffix "'" (lib.removePrefix "'" x);
      parse = rule:
        let f = map unquote (builtins.filter (x: x != "") (lib.splitString " " rule)); in
        if builtins.length f >= 5 && builtins.elem (builtins.head f) [ "d" "D" "z" "Z" ]
        then [{
          path = builtins.elemAt f 1;
          mode = builtins.elemAt f 2;
          owner = builtins.elemAt f 3;
          group = builtins.elemAt f 4;
          acl = "";
        }]
        else if builtins.length f >= 2 && lib.hasPrefix "a" (builtins.head f)
        then [{
          path = builtins.elemAt f 1;
          mode = "";
          owner = "";
          group = "";
          acl = lib.last f;
        }]
        else [ ];
    in
    builtins.concatMap parse config.systemd.tmpfiles.rules;

  # Host paths containers bind-mount, and the user the container runs as.
  # A container writing to a bind mount it cannot write is the single most
  # common way a server module here fails, and it fails silently at runtime.
  containerMounts = lib.concatLists (lib.mapAttrsToList
    (name: c: map
      (v:
        let parts = lib.splitString ":" v; in
        {
          container = name;
          hostPath = builtins.head parts;
          containerPath = if builtins.length parts > 1 then builtins.elemAt parts 1 else "";
          readOnly = builtins.elem "ro" parts;
          user = c.user or "";
        })
      (builtins.filter (v: lib.hasPrefix "/" v) (c.volumes or [ ])))
    (config.virtualisation.oci-containers.containers or { }));

  pathsJson = pkgs.writeText "matrix-health-paths.json" (builtins.toJSON {
    declared = tmpfilesOwnership;
    mounts = containerMounts;
  });

  # The smoke suites, as store paths. `matrix health check-modules` runs the
  # same files tests/ holds rather than a reimplementation of them, so there is
  # one definition of what "the modules work" means.
  moduleTests = [
    { name = "fct"; script = ../../../tests/matrix-fct-smoke-test.sh; }
    { name = "security-manager"; script = ../../../tests/matrix-security-manager-smoke-test.sh; }
  ];

  moduleTestsJson = pkgs.writeText "matrix-module-tests.json" (builtins.toJSON
    (map (t: { inherit (t) name; script = toString t.script; }) moduleTests));

  # What `matrix health check-android` runs on a phone, sent over SSH: a file
  # here, not a package there — a phone runs only what cache.nixos.org has.
  # Shellchecked when it is built, like the scripts of every mkApp.
  androidProbe = pkgs.writeTextFile {
    name = "health-android-probe.sh";
    text = builtins.readFile ./health-android-probe.sh;
    checkPhase = "${pkgs.shellcheck}/bin/shellcheck --shell=bash \"$target\"";
  };

  loggerConfig = pkgs.writeText "matrix-logger.json" (builtins.toJSON {
    targets = map (t: { inherit (t) name selector; path = loggerTargetPath cfg.logger.directory t; })
      cfg.logger.targets;
  });

  # Where this host's logger writes, for `matrix health check-services`: the
  # same paths the logger is built with, and whether it runs here at all.
  loggerTargetsJson = pkgs.writeText "matrix-logger-targets.json" (builtins.toJSON {
    enabled = cfg.logger.enable;
    inherit (cfg.logger) directory;
    targets = map (t: { inherit (t) name; path = loggerTargetPath cfg.logger.directory t; })
      cfg.logger.targets;
  });

  # The named JSON logs `matrix log <name>` can read, baked in the same way
  # the host registry is. Both the CLI's own kind list and its
  # per-host readers come from this one file, so a name that resolves in
  # `matrix log` cannot disagree with the path that gets tailed.
  #
  # Every entry the logger writes is a log path too — a target names a file,
  # and there is no reason to declare it a second time to be able to read it.
  # Duplicates are resolved name-first, with logPaths winning, so a host can
  # point a name somewhere else without also having to stop the logger writing
  # it.
  #
  # Every entry carries the host it belongs to, because the same log lives at
  # a different path on each machine (/home/alice/… vs /home/bob/…, and the
  # file name carries the host name). `matrix log <name>` fans out to every
  # host and must tail THAT host's file there — so the paths of every host
  # are baked in, from every host file (matrix.machine.logs), not just this host's own.
  logPathEntries = lib.unique (
    # This host first: its options may differ from the file.
    map (e: { inherit (e) name path; host = hostName; })
      (cfg.logPaths ++ targetEntries cfg.logger.directory cfg.logger.targets)
    # Then every other host, from its host file (matrix.machine.logs).
    ++ lib.concatLists (lib.mapAttrsToList
      (host: entry:
        map (e: { inherit (e) name path; host = host; })
          ((entry.logPaths or [ ])
            ++ targetEntries (defaultLoggerDir host) (entry.loggerTargets or [ ])))
      (removeAttrs (lib.mapAttrs (_: m: m.logs or { }) machines) [ hostName ]))
    # Last, so a path a host file names wins: a phone's own logs, where
    # its services write them (modules/android/services: password-watch,
    # boot-watch), in its login user's home. $HOME is left for the phone's
    # shell to fill in: the reader runs there, over SSH, as that user, and
    # the phone's home is not known here.
    ++ lib.concatLists (lib.mapAttrsToList
      (host: h: lib.optionals (h.seraph && watched host) (map
        (name: { inherit name host; path = "$HOME/.local/share/matrix/${host}-${name}.json"; })
        [ "password" "boot" ]))
      net.hosts)
  );

  logPathsJson = pkgs.writeText "matrix-log-paths.json" (builtins.toJSON logPathEntries);

  # The kinds `matrix log` reads from the journal, for its help screen.
  journalKinds = [
    { action = "all"; desc = "Everything this repo writes to the journal, merged"; }
    { action = "sync"; desc = "sync-backup-manager runs and restores, and Syncthing events"; }
    { action = "file"; desc = "cp/mv/rm/curl/wget/scp/git clone, from the fct wrappers and shims, and the file picker's copies and moves"; }
    { action = "build"; desc = "NixOS generation changes"; }
    { action = "security-update"; desc = "Security updates starting on reachable NixOS hosts and the packages being fixed"; }
    { action = "boot"; desc = "Each start and wake from sleep, and how each boot ended"; }
    { action = "network-device"; desc = "Local-network scan results"; }
    { action = "password"; desc = "Wrong passwords typed: lock screen, sudo, su, polkit, login screen, SSH"; }
    { action = "access"; desc = "SSH logins that are not your machines with your keys, sudo refused, accounts changed"; }
    { action = "storage"; desc = "How full every physical disk is; a low one is a warn, an almost full one a fail"; }
    { action = "logger"; desc = "The log-persisting service itself"; }
    { action = "system"; desc = "journald err..emerg — journald's own, not ours"; }
    { action = "login"; desc = "sshd and logind — journald's own, not ours"; }
  ];

  # Every name that is a file somewhere, with where it lives. A name that is
  # also a journal kind above is read from the file wherever there is one —
  # said on that line, so the screen does not claim "journal" for a file.
  fileKindNames = lib.unique (map (e: e.name) logPathEntries);
  fileKindWhere = name:
    let
      here = lib.findFirst (e: e.name == name && e.host == hostName) null logPathEntries;
      hosts = lib.unique (map (e: e.host) (lib.filter (e: e.name == name) logPathEntries));
    in
    if here != null then "file: ${here.path}"
    else "file on ${lib.concatStringsSep ", " hosts}";

  logKindItems =
    map
      (k: k // lib.optionalAttrs (builtins.elem k.action fileKindNames) {
        desc = "${k.desc} (${fileKindWhere k.action})";
      })
      journalKinds
    ++ map (name: { action = name; desc = fileKindWhere name; })
      (lib.filter (name: !(lib.any (k: k.action == name) journalKinds)) fileKindNames);

  # Logger targets as { name, path } log entries.
  targetEntries = directory: targets:
    map (t: { inherit (t) name; path = loggerTargetPath directory t; }) targets;

  # A target's file. Defaults to <directory>/<name>.json rather than being
  # required, because the name already says what the file should be called.
  # Resolved here, not in the script, so `matrix log` and the logger cannot
  # disagree about it.
  loggerTargetPath = directory: target:
    if (target.path or null) != null then target.path
    else "${directory}/${target.name}.json";

  # The logger directory a host uses when it sets none: the option default,
  # worked out for any host from its secrets entry.
  defaultLoggerDir = host:
    "/home/${(net.hosts.${host} or { user = "nobody"; }).user}/.local/share/matrix/${host}-journalctllogs";

  themeApp = import ./theme.nix { inherit pkgs printer; };

  matrixApp = printer.mkApp {
    name = "matrix";
    description = "Build, maintain and monitor the machines in this repo.";
    usage = "matrix <command> [--json]";

    help = [
      {
        section = "Commands";
        items = [
          { action = "build [host]"; desc = "Pull main in ~/Matrix and rebuild on the chosen host (default here)"; }
          { action = "update [host]"; desc = "Pull main, update the flake, commit and push flake.lock, then build on that host"; }
          { action = "security-update [host]"; desc = "Check for security fixes or pause scheduled checks with --pause [hours]"; }
          { action = "clean [host]"; desc = "Clean up Nix, temporary files and Docker. Use --dry-run to preview or --report to see disk usage."; }
          { action = "<any of these> --stop"; desc = "Stop the job running on the chosen host. For example, matrix build --stop also stops an update."; }
          { action = "<any of these> --stop-force"; desc = "Use the original command to interrupt even during installation. This can leave the system partly configured."; }
          { action = "<any of these> --log"; desc = "Show the last log of that job, like matrix build --log"; }
          { action = "monitor"; desc = "The live screen: every machine at once, what moves, health, security, sync, history"; }
          { action = "connections"; desc = "Local Wi-Fi, Bluetooth, audio devices and Tailscale"; }
          { action = "services"; desc = "Every matrix-* unit, on every NixOS host"; }
          { action = "devices"; desc = "Which devices answer over SSH, NixOS or not"; }
          { action = "status current"; desc = "What is running right now, on every device"; }
          { action = "status history"; desc = "What finished lately, on every host, newest first"; }
          { action = "health"; desc = "Check this host — `matrix health` lists the checks"; }
          { action = "log <kind>"; desc = "Every event of a kind, from every host, newest first; --watch to follow"; }
          { action = "sync"; desc = "Sync pairs and borg backups: what is set up, run one now, restore"; }
          { action = "shell"; desc = "List and inspect local OpenShell sandboxes, or use shell --pick or shell NAME [COMMAND ...]"; }
          { action = "shell config [--path PATH] [COMMAND ...]"; desc = "Open any folder in the Matrix project. Run system-helper hosts inside for read-only checks or add codex where configured."; }
          { action = "shells"; desc = "Same as shell. Use matrix shells list to see the sandboxes on this machine"; }
          { action = "security"; desc = "Every machine compared, network devices, and the shield: firewall, ports, logins, VPN"; }
          { action = "voice"; desc = "Where the sound plays: one machine's sound on others, paused, resumed"; }
          { action = "config <host> [module | --pick | --nvim]"; desc = "Edit a host or module. Choose one with fzf or edit several together in Neovim"; }
          { action = "theme"; desc = "Switch colors with --pick, list themes or edit a personal profile"; }
          { action = "vault"; desc = "Manage Vaultwarden items, refresh keys and update the local copy"; }
          { action = "miracast"; desc = "Miracast: send this screen to a TV, receive a phone's screen here, status"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--json"; desc = "Machine-readable output (status, log, theme and --help)"; }
          { action = "-h, --help"; desc = "Show this help; every command and subcommand has its own"; }
        ];
      }
      {
        section = "Environment";
        items = [
          { action = "NO_COLOR"; desc = "Disable color; also disabled automatically when piped"; }
          { action = "MATRIX_COLOR"; desc = "always or never, to override the automatic choice"; }
          { action = "MATRIX_PAGER"; desc = "The pager for `matrix log` (else PAGER, else less)"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "matrix-copy"; desc = "Pipe input to the available clipboards on this machine and its trusted peers"; }
          { action = "matrix vpn, matrix tor"; desc = "Short for `matrix security shield vpn` and `… shield tor`"; }
          { action = "check-health"; desc = "The old name of `matrix health check-all`; still works"; }
        ];
      }
    ];

    paths = [
      { name = "builds"; path = "~/.local/state/matrix/builds"; desc = "The last three builds and updates, plus three security checks"; }
      { name = "no fix yet"; path = "~/.local/state/matrix/security-open.json"; desc = "Open security reports and recent package fixes installed on this machine"; }
      { name = "logs"; path = cfg.logger.directory; desc = "File copies matrix-logger keeps, one <name>.json per target"; }
      { name = "live state"; path = "$XDG_RUNTIME_DIR/matrix/fct"; desc = "Operations running right now, read by `matrix status current`"; }
      { name = "hosts"; path = "the vault notes host-<name>"; desc = "Which hosts to fan out to"; }
      { name = "journal"; path = "journalctl -t matrix-*"; desc = "Where journal-backed kinds are read from"; }
      { name = "log files"; path = "${logPathsJson}"; desc = "name -> JSON file, for the file-backed kinds"; }
    ];

    # Every command with more to say than its one line has a screen of its
    # own; the rest get one made from their line (see printer-helper-lib).
    topics = map (name: {
      inherit name;
      usage = if name == "clean"
        then "matrix clean [host] [[--deep | --openshell] [--dry-run] | --report | --stop | --stop-force | --log]"
        else if name == "security-update"
        then "matrix security-update [host] [--pause [hours] | --resume | --status | --stop | --stop-force | --log]"
        else "matrix ${name} [host] [--stop | --stop-force | --log]";
      description = {
        build = "Pull main in ~/Matrix, fetch the vault and switch to the new system.";
        update = "Pull main in ~/Matrix, update the flake, commit only flake.lock, push and rebuild.";
        security-update = "Check for security fixes and install a tested update. Each check refreshes the No fix yet panel in matrix monitor --tab security.";
        clean = "Collect unreachable Nix files, deduplicate the store and apply system temporary-file rules. Keep all generations, tagged images, journals and Trash by default.";
      }.${name};
      help = [{
        section = "How it runs";
        items = [
          { action = "host"; desc = "This machine by default. A remote NixOS host runs its own command over SSH."; }
          { action = "permissions"; desc = "The main user on each NixOS host can run this job without a sudo password."; }
          { action = "Ctrl+C"; desc = if name == "clean"
            then "Stop watching a routine or deep cleanup. It continues in the background. Previews, reports and OpenShell review run in the foreground."
            else "Stop following the log. The job continues in the background."; }
          { action = "already busy"; desc = if name == "clean"
            then "Routine and deep cleanup exit 75 during builds, updates, activation or Docker imports. A routine request follows an existing cleanup. Retry --deep when the host is free."
            else "Follow the running Matrix job. If another NixOS installation is running outside Matrix, wait for it to finish and try again."; }
          { action = "--log"; desc = "Show the last saved ${name} log, finished or still running, without starting a job."; }
          { action = "--stop"; desc = "Stop any build, update, security update or cleanup on the chosen host. Installation is protected."; }
          { action = "--stop-force"; desc = if name == "clean"
            then "Stop only a cleanup. Files already deleted stay deleted."
            else "Use the original command, as in matrix ${name} mjolnir --stop-force. Interrupting installation can leave the system partly configured."; }
        ] ++ lib.optionals (name == "clean") [
          { action = "Docker"; desc = "If running, remove dangling images and eligible build cache older than 7 days. Keep containers, volumes and networks."; }
          { action = "--deep"; desc = "Also remove all images unused by containers, Nix generations older than 30 days and archived journals beyond 14 days or 1G. Local runs permanently empty home Trash on the system disk."; }
          { action = "--openshell"; desc = "Review obsolete, stopped OpenShell environments. Select names and confirm to remove their private files. No other cleanup runs."; }
          { action = "--dry-run"; desc = "Preview candidates without deleting anything. Combine with --deep or --openshell to preview those modes."; }
          { action = "--report"; desc = "Show disk usage for the system, Nix store, temporary files, journals, Docker and local home Trash."; }
        ] ++ lib.optional (name == "update" || name == "security-update") {
          action = "downloads";
          desc = "If Nix reports a truncated archive, Matrix waits two seconds and retries the flake update once.";
        } ++ lib.optional (name == "clean" && cfg.cleanAbovePercent != null) {
          action = "automatic";
          desc = "Run routine cleanup once when / exceeds ${toString cfg.cleanAbovePercent}% used. If busy, check again next minute. Keep the home Trash.";
        } ++ lib.optionals (name == "security-update") [
          { action = "--pause [hours]"; desc = "Skip scheduled checks for one hour by default, or use --pause 4 for four hours. Running jobs and manual checks continue."; }
          { action = "--status"; desc = "Show whether scheduled checks are paused and when the pause expires on this host."; }
          { action = "--resume"; desc = "Clear the pause early. Checks resume at the next scheduled time."; }
          { action = "timer"; desc = "The timer defers on resource pressure or expensive local builds (exit 75). Use --log for the reason. A manual run keeps the security checks."; }
        ] ++ lib.optional (name != "clean") {
          action = "resources";
          desc = "The Nix daemon has separate CPU, RAM and swap limits from pmc.slice. They apply to manual and scheduled builds.";
        } ++ lib.optional (name != "clean") {
          action = "space";
          desc = "Check for ${toString cfg.minBuildFreeGiB} GiB free on /nix/store and 2 GiB on /tmp. If low, collect unreferenced Nix files and check again.";
        } ++ lib.optional (name == "build") {
          action = "build <phone> [adb|adb:<serial>]";
          desc = "Apply with Nixup over the configured connection. Use adb for one authorized USB phone or adb:<serial> to select a device.";
        };
      }];
    }) [ "build" "update" "security-update" "clean" ] ++ [
      {
        name = "connections";
        description = "List local devices or change one setting in the current desktop session.";
        usage = "matrix connections --json [--scan KIND | --toggle KIND | --select KIND ID]";
        help = [{
          section = "Options";
          items = [
            { action = "--json"; desc = "Show available devices, current selections and switch states"; }
            { action = "--scan wifi|bluetooth"; desc = "Rescan Wi-Fi or turn on Bluetooth and discover nearby devices"; }
            { action = "--toggle KIND"; desc = "Switch wifi, bluetooth or tailscale, or mute or unmute speaker or mic"; }
            { action = "--select KIND ID"; desc = "Connect wifi or bluetooth by address, or set the default speaker or mic by ID"; }
            { action = "--password-stdin"; desc = "Read a Wi-Fi passphrase from standard input for --select wifi"; }
          ];
        }];
      }
      {
        name = "monitor";
        description = "A live screen of every machine at once, in tabs.";
        usage = "matrix monitor [--tab <tab>] [--host <name>] [--demo] [--print <tab>] [--temperatures | --bar | --caffeine] [--json]";
        help = [
          {
            section = "Tabs";
            items = [
              { action = "1 Overview"; desc = "Every machine at a glance, what needs you, the last hour, what moves now"; }
              { action = "2 Network"; desc = "Traffic between machines, how each reaches the internet (Tor, VPN, DNS; red on a Wi-Fi you do not trust without a VPN or Tor), ports, the devices on each local network and who saw them"; }
              { action = "3 Machines"; desc = "One machine in depth: graphs, cores, disks, every process (sort, search), timers, services by area (full screen says what each does)"; }
              { action = "4 Health"; desc = "The checks about each machine, in the same groups on every one, and every secret's and key's days left"; }
              { action = "5 Security"; desc = "Compare machines, see failed logins and knocks with network and MAC details, and review open and recently installed package fixes"; }
              { action = "6 Sync"; desc = "Every disk and its folders with the pairs, backups and Syncthing between them, live; each pair hour by hour"; }
              { action = "7 Files"; desc = "Copies, syncs and downloads as they run, what arrived in each download folder, every file change"; }
              { action = "8 History"; desc = "Every record from every machine, with filters and search"; }
              { action = "9 Commands"; desc = "Every command each machine can run — restart, sleep, Wi-Fi, Bluetooth, hotspot, location, dark mode, do not disturb, screen recording… — typed to find, Enter to run"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "--tab <tab>"; desc = "Start on a tab: overview, network, machines, health, security, sync, files, history, commands"; }
              { action = "--host <name>"; desc = "Start on a machine: the one Machines, Health and Security show"; }
              { action = "--demo"; desc = "Made-up machines, to try the screen without touching any"; }
              { action = "--print <tab>"; desc = "Print one screen of a tab as text and exit (--size 160x48, --wait <seconds>, --panel <n>, --full)"; }
              { action = "--raw"; desc = "Every message every machine sends, as JSON lines"; }
              { action = "--bar --json"; desc = "Stream local panel readings every two seconds as JSON lines. Includes temperatures, disks, top processes, sync, sound, builds, automatic security update pauses, Wi-Fi trust and VPNs. Add --demo for one sample."; }
              { action = "--caffeine --host <name> --json"; desc = "Stream Caffeine status for one reachable desktop or phone. Use --demo for one offline sample."; }
              { action = "--temperatures --json"; desc = "Read local CPU, GPU and battery temperatures in Celsius. Missing readings are null. No other machines are contacted."; }
              { action = "--tab files --json"; desc = "Stream FCT jobs and new file changes from permitted NixOS hosts. Shows both endpoints and the initiating host. Use --demo to try it offline."; }
              { action = "--tab commands --json"; desc = "List commands from all connected agents and the names of unavailable machines. Use --wait <seconds> to change the six-second deadline."; }
              { action = "--ask <what>"; desc = "With --host: one machine's health, shield or actions (its commands) answer as JSON (a phone's too)"; }
              { action = "--agent"; desc = "The agent itself: what the screen starts on each machine over SSH"; }
              { action = "-h, --help"; desc = "Show this screen; inside the monitor, ? explains every key and symbol"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "every machine"; desc = "Each measures itself: this one in the program, the others over SSH"; }
              { action = "the phone"; desc = "An Android agent sent over SSH: every process, apps, sockets, Nixup's services, disks, logins, its own checks"; }
              { action = "basic view"; desc = "A NixOS host not rebuilt with this yet: CPU, memory, disks, network, battery"; }
              { action = "keys"; desc = "Alt+j/k (1-9): tabs · Alt+h/l: panel · Enter: full screen · Esc: back · i: details, c there copies them · q: quit"; }
              { action = "commands"; desc = "Typing searches and Enter runs; ! asks first (it can cut a machine off or take it down) · F1: help · Ctrl+C: quit"; }
            ];
          }
        ];
      }
      {
        name = "status";
        description = "What is running now, and what ran before, on every host.";
        usage = "matrix status <current|history> [options]";
        help = [
          {
            section = "Views";
            items = [
              { action = "current"; desc = "Running right now: file operations with progress, and matrix units mid-run"; }
              { action = "history"; desc = "Finished lately: copies, syncs, backups, git-syncs, builds, newest first"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "--json"; desc = "A JSON array instead of the table"; }
              { action = "-h, --help"; desc = "Show this screen"; }
            ];
          }
        ];
        topics = [
          {
            name = "current";
            description = "What is running right now, on every device.";
            usage = "matrix status current [--json]";
            help = [
              {
                section = "Shows";
                items = [
                  { action = "file operations"; desc = "cp, mv, rsync, curl… started through fct, with progress, rate and eta"; }
                  { action = "matrix units"; desc = "Any matrix-* unit mid-run (a sync, a backup, a git-sync), and for how long"; }
                  { action = "waiting to retry"; desc = "A unit that failed and is about to run again"; }
                  { action = "hosts"; desc = "Which hosts answered; the phone and other non-NixOS devices: reachable or not"; }
                ];
              }
              {
                section = "Options";
                items = [
                  { action = "--json"; desc = "One array: file-operation, unit, host and device entries"; }
                  { action = "-h, --help"; desc = "Show this screen"; }
                ];
              }
            ];
          }
          {
            name = "history";
            description = "What finished lately, on every host, newest first.";
            usage = "matrix status history [--limit <n>] [--kind <kind>]... [--json]";
            help = [
              {
                section = "Options";
                items = [
                  { action = "--limit <n>"; desc = "How many actions to show (50)"; }
                  { action = "--kind <kind>"; desc = "Only this log kind; repeat for several (default: file sync git-sync build)"; }
                  { action = "--json"; desc = "The records, newest first, as one JSON array"; }
                  { action = "-h, --help"; desc = "Show this screen"; }
                ];
              }
              {
                section = "Notes";
                items = [
                  { action = "outcomes only"; desc = "Records that say how something ended (success, warn, fail), not that it started"; }
                  { action = "kinds"; desc = "Any kind `matrix log` knows; a kind no host keeps is left out quietly"; }
                  { action = "syncthing"; desc = "Its per-file events are left out unless asked for with --kind sync"; }
                ];
              }
            ];
          }
        ];
      }
      {
        name = "health";
        description = "Exercise this host and report what is broken.";
        usage = "matrix health <check-name>... [--online] [--json]";
        help = [
          {
            section = "Checks";
            items = [
              { action = "check-all"; desc = "Every check below except check-modules"; }
              { action = "check-services"; desc = "Each matrix service on this host, exercised for real"; }
              { action = "check-system"; desc = "How the last build ended, failed units, recent generations, how recent boots ended, free space on every disk"; }
              { action = "check-version"; desc = "Whether this NixOS release is still supported, what is pinned here, and what has gone stale"; }
              { action = "check-secrets"; desc = "Days left on every secret that records an expiry, Tailscale's included"; }
              { action = "check-path-permissions"; desc = "Declared owners vs what is on disk, and container bind mounts"; }
              { action = "check-android"; desc = "Each phone over the tailnet: connection, Nixup and its units, network, battery, storage, apps, settings"; }
              { action = "check-modules"; desc = "The tests/ smoke suites — builds packages, takes minutes"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "--online"; desc = "On check-version: ask GitHub what the newest revision is"; }
              { action = "--json"; desc = "One JSON object: every row with its detail in full, and the counts"; }
              { action = "-h, --help"; desc = "Show this screen"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "(no argument)"; desc = "Shows this screen; check-all runs every check"; }
              { action = "several checks"; desc = "matrix health check-version check-secrets runs both"; }
              { action = "outcomes"; desc = "ok, warn (worth a look, not a failure), fail, skip (does not apply here)"; }
              { action = "exit status"; desc = "Non-zero if anything failed, so it works in a script; warnings do not count"; }
              { action = "check-modules"; desc = "Excluded from check-all — it is slow and needs nix"; }
              { action = "flake inputs"; desc = "This flake's own inputs; the inputs of inputs move with them"; }
              { action = "floating tags"; desc = "An image on :latest or :release is reported as unpinned"; }
              { action = "phones"; desc = "check-android: every machine whose matrix.machine.system is \"android\"; one away is a warning"; }
              { action = "phone drift"; desc = "check-android warns about changes to apps or settings. Run matrix build <phone> to apply the config."; }
              { action = "check-health"; desc = "The old name for check-all; still works"; }
            ];
          }
        ];
      }
      {
        name = "log";
        description = "Read this repo's events, from every host at once.";
        usage = "matrix log <kind>... [--watch] [--json] [--error] [--alerts] [--notify]";
        help = [
          {
            section = "Kinds";
            items = logKindItems;
          }
          {
            section = "How a screen is ordered";
            items = [
              { action = "matrix log <kind>"; desc = "The whole history, every host merged, newest first, in a pager"; }
              { action = "matrix log <kind> --watch"; desc = "The last few of every host oldest first, then new ones live"; }
              { action = "several kinds"; desc = "matrix log file file-watch merges both into one timeline"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "--watch, -f"; desc = "Follow new records live, until Ctrl+C"; }
              { action = "--json"; desc = "One JSON record per line, in the same order, without color"; }
              { action = "--error"; desc = "Only records whose status is fail or warn"; }
              { action = "--alerts"; desc = "Only records marked as alerts: a backup or sync that did real work, or failed"; }
              { action = "--notify"; desc = "Also raise each new record as a desktop notification (watches)"; }
              { action = "--limit <n>"; desc = "At most n records (with --watch: n earlier ones per host)"; }
              { action = "--no-pager"; desc = "Print straight out; there is no pager when piped either"; }
              { action = "-h, --help"; desc = "Show this screen"; }
            ];
          }
          {
            section = "Environment";
            items = [
              { action = "MATRIX_PAGER"; desc = "The pager (else PAGER, else less -RFX: colors kept, quits when it fits)"; }
              { action = "MATRIX_LOG_BACKLOG"; desc = "Earlier records per host --watch starts with (30)"; }
            ];
          }
        ];
      }
      {
        name = "voice";
        description = "Which machine's sound plays where: send one machine's sound to others, pause it, resume it.";
        usage = "matrix voice [to <host>… | <from> to <host>… | from <host> | back | pause [<host>] | resume [<host>]] [--json]";
        help = [
          {
            section = "Commands";
            items = [
              { action = "(nothing)"; desc = "Where each machine's sound plays now, and what each one plays"; }
              { action = "to <host>…"; desc = "This machine's sound plays on those machines, and stops playing here"; }
              { action = "<from> to <host>…"; desc = "Another machine's sound, the same way; name <from> too to keep it playing there"; }
              { action = "from <host>"; desc = "That machine's sound plays here"; }
              { action = "back"; desc = "Every machine plays its own sound again"; }
              { action = "pause [<host>]"; desc = "The sound stops: its players pause, the machines playing it go quiet"; }
              { action = "resume [<host>]"; desc = "It goes on where it stopped"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "--json"; desc = "Every machine's answer as JSON"; }
              { action = "-h, --help"; desc = "Show this screen"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "its sound"; desc = "Everything a computer plays, or MPD music on phones that still run MPD"; }
              { action = "the phone's music"; desc = "Reaches the others only while MPD plays: they connect within a second of it starting"; }
              { action = "one at a time"; desc = "A new route undoes the one before; `back` undoes it with none after"; }
              { action = "volume"; desc = "The sending computer's volume keys still set how loud it plays over there"; }
              { action = "delay"; desc = "About a second, Snapcast's buffer: fine for music, not for video"; }
              { action = "pause"; desc = "Media players (MPRIS, the phone's MPD) pause and go on where they were; other sound is cut"; }
              { action = "which sound"; desc = "pause and resume act on the sound other machines play now, else this machine's"; }
              { action = "lasts"; desc = "Through restarts, in ~/.local/state/matrix/voice; the phone's app until it restarts"; }
              { action = "the phone"; desc = "Plays its music itself (MPD's Phone output) and sends it with MPD's Snapcast output; other machines' sound through its Snapcast app"; }
              { action = "needs"; desc = "modules/system/services/snapcast on each computer; on the phone the Snapcast app and MPD"; }
              { action = "self <…>"; desc = "What another machine's matrix voice runs here over SSH"; }
            ];
          }
        ];
      }
    ];

    # iproute2 for the health checks that read addresses and routes. less is the pager `matrix log` uses; curl is
    # how check-version --online asks GitHub.
    # pipewire, playerctl and mpc are for `matrix voice`: the default output,
    # the media players, the phone's MPD.
    runtimeInputs = with pkgs; [ openssh jq coreutils util-linux systemd gnugrep gnused findutils iproute2 less curl pipewire playerctl mpc tmux ];

    # SC2016: the readers pass literal, unexpanded scripts into `bash -c
    # '...'` (both a local setsid wrapper and the remote ssh command) — the
    # single quotes are correct there.
    excludeShellChecks = [ "SC2016" ];

    # The _OVERRIDE forms exist so the reader can be exercised against a
    # scratch registry and a single fake host without a rebuild — the same
    # convention matrix-logger, sync-backup-manager and security-manager already use.
    preamble = ''
      HOSTS_JSON="''${MATRIX_HOSTS_JSON_OVERRIDE:-${hostsJson}}"
      BUILD_TARGETS="${buildTargets}"
      BUILD_WORKER="${lib.getExe buildWorker}"
      DEVICES_JSON="''${MATRIX_DEVICES_JSON_OVERRIDE:-${devicesJson}}"
      LOG_PATHS_JSON="''${MATRIX_LOG_PATHS_OVERRIDE:-${logPathsJson}}"
      LOGGER_TARGETS_JSON="''${MATRIX_LOGGER_TARGETS_OVERRIDE:-${loggerTargetsJson}}"
      SYNC_CLI="${syncCli}"
      SECURITY_CLI="${securityCli}"
      STORAGE_CLI="${storageCli}"
      VPN_CLI="${vpnCli}"
      TOR_CLI="${torCli}"
      CONFIG_CLI="${lib.getExe config.programs.nx-vault.configCli}"
      THEME_CLI="${themeApp}/bin/matrix-theme"
      VAULT_CLI="${config.programs.nx-vault.cli}/bin/matrix-vault"
      MIRACAST_CLI="${miracastCli}"
      SHELL_CLI="${shellCli}"
      DPI_PROXY="${dpiProxy}"
      VERSIONS_JSON="${versionsJson}"
      SECRET_EXPIRY_JSON="''${MATRIX_SECRET_EXPIRY_OVERRIDE:-${secretExpiryJson}}"
      HEALTH_PATHS_JSON="${pathsJson}"
      MODULE_TESTS_JSON="${moduleTestsJson}"
      ANDROID_PROBE="''${MATRIX_ANDROID_PROBE_OVERRIDE:-${androidProbe}}"
      REPO_FLAKE="${toString ../../../..}"
      CURRENT_HOST="''${MATRIX_CURRENT_HOST_OVERRIDE:-${config.networking.hostName}}"
      CONNECTIONS_PYTHON="${pkgs.python3}/bin/python3"
      CONNECTIONS_SCRIPT="${./connections.py}"
      MONITOR_BIN="${monitorBin}"
      export MATRIX_SECURITY_UPDATES_ENABLED="${lib.boolToString cfg.securityUpdates.enable}"
      MONITOR_APPS="${androidAppsJson}"
      VOICE_JSON="${voiceJson}"
      VOICE_ANDROID="''${MATRIX_VOICE_ANDROID_OVERRIDE:-${voiceAndroid}}"
    '';

    # One script in several files, in this order: what they all share, then
    # the readers, the views built on them, and the dispatcher last.
    text = lib.concatMapStrings (file: import file { }) [
      ./common-script.nix
      ./log-script.nix
      ./status-script.nix
      ./health-script.nix
      ./health-android-script.nix
      ./voice-script.nix
      ./build-script.nix
      ./matrix-script.nix
    ];
  };

  # Clipboard contents can be private. Only include machines that allow
  # access in both directions, as for sending a project with `pmc build -m`.
  copyApp = printer.mkApp {
    name = "matrix-copy";
    description = "Copy standard input to the available clipboards in this machine's group.";
    usage = "command | matrix-copy  or  matrix-copy < file";
    help = [
      {
        section = "Examples";
        items = [
          { action = "ls | matrix-copy"; desc = "Copy the directory listing"; }
          { action = "matrix-copy < file.md"; desc = "Copy the contents of file.md"; }
          { action = "ls | xsel --clipboard --input"; desc = "Programs such as gh can copy through matrix-copy too"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "Group"; desc = "This machine and trusted hosts that allow each other access through matrix.machine.access"; }
          { action = "Commands"; desc = "Copies from wl-copy, xclip, xsel, termux-clipboard-set and pbcopy go to the group. Reads stay local."; }
          { action = "Clipboards"; desc = "Use Wayland, X11 or termux-clipboard-set where available"; }
          { action = "Result"; desc = "Skip offline hosts and missing clipboards. Fail if no clipboard accepts the input."; }
        ];
      }
    ];
    runtimeInputs = with pkgs; [ bash openssh python3 systemd wl-clipboard xclip ];
    text = ''
      if help_wanted "$@"; then help_output "$@"; exit 0; fi
      if (( $# != 0 )) || [[ -t 0 ]]; then help_output >&2; exit 2; fi
      exec python3 -I ${./matrix-copy.py} ${./copy-receiver.sh} ${lib.escapeShellArgs (builtins.attrNames net.peers)}
    '';
  };

  # gh and other programs look for executables, even outside an interactive
  # shell. Keep the native tools ahead of the forwarding commands inside
  # the adapter so reads and local-only options still work.
  copyCommand = pkgs.writeShellApplication {
    name = "matrix-copy-command";
    runtimeInputs = [ copyApp pkgs.coreutils pkgs.wl-clipboard pkgs.xclip pkgs.xsel ];
    text = builtins.readFile ./copy-command.sh;
  };
  copyCommands = pkgs.runCommand "matrix-clipboard-commands" { } ''
    mkdir -p "$out/bin"
    ln -s ${copyCommand}/bin/matrix-copy-command "$out/bin/.matrix-copy"
    for name in wl-copy xclip xsel termux-clipboard-set pbcopy; do
      ln -s .matrix-copy "$out/bin/$name"
    done
  '';

  loggerApp = printer.mkApp {
    name = "matrix-logger";
    description = "Persist selected journal identifiers to files.";
    usage = "matrix-logger";

    help = [
      {
        section = "Options";
        items = [
          { action = "-h, --help"; desc = "Show this help"; }
          { action = "--json"; desc = "Machine-readable help"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "targets"; desc = "Declared in services.matrix.logger.targets"; }
          { action = "format"; desc = "One JSON record per line, as log_output writes them"; }
          { action = "reading them"; desc = "matrix log <name> — every target is registered as a log kind"; }
        ];
      }
    ];

    paths = [
      { name = "logs"; path = cfg.logger.directory; desc = "One <name>.json per target, plus one rolled <name>.json.1"; }
      { name = "config"; path = "${loggerConfig}"; desc = "Targets, generated from the module options"; }
    ];

    runtimeInputs = with pkgs; [ systemd jq coreutils ];

    # The _OVERRIDE forms exist so the service can be exercised against a
    # scratch directory without a rebuild — same convention fct uses.
    preamble = ''
      LOGGER_CONFIG="''${LOGGER_CONFIG_OVERRIDE:-${loggerConfig}}"
      LOGGER_DIR="''${LOGGER_DIR_OVERRIDE:-${cfg.logger.directory}}"
      LOGGER_MAX_BYTES="${toString cfg.logger.maxBytes}"
      LOGGER_RETRY_SECONDS="${toString cfg.logger.retrySeconds}"
      MATRIX_LOG_HOST="${config.networking.hostName}"
    '';

    text = import ./logger-script.nix { };
  };
in
{
  imports = [ ./build-limits.nix ];

  options.services.matrix = {
    # Every service module in this tree exposes its built CLI the same way, so
    # anything that needs the derivation rather than the PATH entry — the smoke
    # suites, matrix's own dispatch — reaches for one option name. matrix is
    # the one that IS on PATH; the others are reached through it.
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "The built matrix CLI.";
    };

    minBuildFreeGiB = lib.mkOption {
      type = lib.types.ints.positive;
      default = 15;
      description = "Minimum free GiB on the Nix store filesystem before a Matrix build.";
    };

    cleanAbovePercent = lib.mkOption {
      type = lib.types.nullOr (lib.types.ints.between 1 99);
      default = null;
      example = 94;
      description = ''
        Run `matrix clean` when the system disk exceeds this percent used.

        Check / every minute as the main user. Clean once until usage falls
        back to this percentage or lower. Wait for builds, updates, activation
        and image imports. Keep home Trash and Nix generations. Leave null
        to disable it.
      '';
    };

    securityUpdates.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run automatic security updates as the main user.";
    };

    securityUpdates.calendar = lib.mkOption {
      type = lib.types.str;
      # The CVE List hourly batch usually arrives around half past.
      default = "*-*-* *:40:00";
      description = "When to check for security fixes, in systemd calendar format.";
    };

    monitor.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Build `matrix monitor`, the live screen, and the agent it starts here.

        Every machine the screen shows in full runs this agent over SSH; a
        host without it still shows, with only CPU, memory, disks, network
        and battery. Off saves building a small Rust program on this host.
      '';
    };

    logPaths = lib.mkOption {
      default = (machines.${hostName}.logs or { }).logPaths or [ ];
      defaultText = lib.literalExpression "matrix.machine.logs.logPaths in this machine's host file";
      description = ''
        Named JSON logs `matrix log <name>` can read. Taken from this machine's host file (matrix.machine.logs).

        Each entry makes `<name>` a log kind next to the journal ones (sync,
        file, build, …). Point it at a service's `logPath` to make that log
        readable from every machine. Every host's paths are baked in from
        their host files, so `matrix log <name>` reads the right file on each
        one. Names set here win over a logger target of the same name.
      '';
      example = lib.literalExpression ''
        [
          { name = "sync"; path = "/var/log/matrix/sync-backup-manager.json"; }
          { name = "security-manager"; path = "/var/log/matrix/security-manager.json"; }
          { name = "file"; path = "/home/alice/.local/state/fct.json"; }
        ]
      '';
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "What to type: `matrix log <name>`.";
          };
          path = lib.mkOption {
            type = lib.types.str;
            description = "Full path to this host's JSON log file.";
          };
        };
      });
    };

    logger = {
      enable = lib.mkEnableOption "matrix-logger, which copies chosen journal logs into files";

      directory = lib.mkOption {
        type = lib.types.str;
        default = "/home/${hostConfig.user.name}/.local/share/matrix/${config.networking.hostName}-journalctllogs";
        description = ''
          Folder for the files of targets that set no `path` of their own.

          Each such target writes `<name>.json` in here.
        '';
      };

      maxBytes = lib.mkOption {
        type = lib.types.int;
        default = 16 * 1024 * 1024;
        description = ''
          Size in bytes at which a file is rolled over.

          One previous file (`<name>.json.1`) is kept. Kept simple on purpose:
          journald already keeps the real history, and these files are copies.
        '';
      };

      retrySeconds = lib.mkOption {
        type = lib.types.int;
        default = 30;
        description = ''
          How long a follower waits before reconnecting to the journal.

          This is normal, not an error: journalctl exits while nothing has
          written under a name yet, and the follower retries until it has.
        '';
      };

      targets = lib.mkOption {
        default = (machines.${hostName}.logs or { }).loggerTargets or [ ];
        defaultText = lib.literalExpression "matrix.machine.logs.loggerTargets in this machine's host file";
        description = ''
          Journal logs to copy into files. Taken from this machine's host file (matrix.machine.logs).

          `selector` is passed to `journalctl` as-is, so it takes any mix of
          `-t`, `-u` or field matches; everything in this repo logs under `-t`.
        '';
        example = lib.literalExpression ''
          [
            { name = "sync"; selector = "-t matrix-sync-backup-manager"; }
            { name = "file"; selector = "-t matrix-fct"; }
          ]
        '';
        type = lib.types.listOf (lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              description = ''
                Name of the log, as in `matrix log <name>`.

                The file is `<directory>/<name>.json` unless `path` is set.
              '';
            };
            selector = lib.mkOption {
              type = lib.types.str;
              description = "journalctl selector, e.g. \"-t matrix-sync-backup-manager\".";
            };

            path = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = ''
                Where to write this target, as JSON records.

                Defaults to `<directory>/<name>.json`. Set it to put one target
                somewhere else, like a bigger disk or a folder that is synced.
                `matrix log <name>` finds it either way.
              '';
            };
          };
        });
      };
    };
  };

  config = lib.mkMerge [
    {
      services.matrix.package = matrixApp;
      environment.systemPackages = [ matrixApp copyApp ];
      # Precede user and system profiles without replacing their packages.
      environment.sessionVariables.PATH = [ "${copyCommands}/bin" ];

      # The main user controls the system through the configuration in ~/Matrix.
      # Keep the worker, Git, vault and log readers outside this permission.
      security.sudo.extraRules = [{
        users = [ net.self.user ];
        runAs = "root";
        commands = map (action: {
          command = "${systemJob} ${action}";
          options = [ "NOSETENV" "NOPASSWD" ];
        }) ([ "build" "switch" "prepare" ] ++ cleanActions);
      }];

      # inotify needs one watch per folder, counted per user. The kernel's
      # default (524288 on mjolnir, from its RAM) ran out on mjolnir: its
      # ~/Storage alone holds about 409000 folders, and an "inotify:" pair
      # over it (sync-backup-manager) shares the user's count with Syncthing,
      # the inotify service and the desktop. inotifywait then stopped with
      # "Please increase the amount of inotify watches allowed per user", and
      # the pair only synced on its fallback timer. A watch costs about 1 KiB
      # of kernel memory only while it is in use; the limit itself costs
      # nothing. NixOS sets 524288 with mkDefault itself, so this one is a
      # step stronger; a host can still set its own.
      boot.kernel.sysctl."fs.inotify.max_user_watches" = lib.mkOverride 900 2097152;

      # Every log under ~/.local/share/matrix belongs to the user. Services
      # that once ran as root left root-owned logs behind, and every later
      # write by the user's own units then failed without a word (mjolnir's
      # sync log went silent this way). Re-applied at every boot and switch.
      #
      # ~/.local and ~/.local/share are the user's too. systemd-tmpfiles makes
      # the missing parents of every log folder here as root, and on a fresh
      # machine (osiris) nothing had made them yet: a root-owned
      # ~/.local/share kept the user's own programs (home-manager, fct) out,
      # and tmpfiles itself then refused to fix anything below it.
      systemd.tmpfiles.rules = [
        "f ${buildLock} 0600 ${net.self.user} root -"
        "d /home/${hostConfig.user.name}/.local - ${hostConfig.user.name} users -"
        "d /home/${hostConfig.user.name}/.local/share - ${hostConfig.user.name} users -"
        "Z /home/${hostConfig.user.name}/.local/share/matrix - ${hostConfig.user.name} users -"
      ];
    }

    (lib.mkIf cfg.securityUpdates.enable {
      # The same lingering user owns pmc.slice, the tmux socket, the
      # checkout, the vault and the existing passwordless switch command.
      systemd.user.timers.matrix-security-update = {
        description = "Check Matrix for security updates";
        wantedBy = [ "timers.target" ];
        unitConfig.ConditionUser = net.self.user;
        timerConfig = {
          OnCalendar = cfg.securityUpdates.calendar;
          Persistent = true;
          RandomizedDelaySec = "10min";
        };
      };
      systemd.user.services.matrix-security-update = {
        description = "Check installed Nix packages and apply Matrix security updates";
        environment.MATRIX_AUTO_SECURITY = "1";
        unitConfig.ConditionUser = net.self.user;
        restartIfChanged = false;
        path = jobPath;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe matrixApp} security-update";
          TimeoutStartSec = "infinity";
          SuccessExitStatus = "130 75"; # Stopped by hand or deferred until the next check.
          SyslogIdentifier = "matrix-security-update";
        };
      };
    })

    (lib.mkIf (cfg.cleanAbovePercent != null) {
      systemd.user.timers.matrix-auto-clean = {
        description = "Check the system disk for automatic Matrix cleanup";
        wantedBy = [ "timers.target" ];
        unitConfig.ConditionUser = net.self.user;
        timerConfig = {
          OnStartupSec = "1min";
          OnUnitInactiveSec = "1min";
          AccuracySec = "1s";
        };
      };
      systemd.user.services.matrix-auto-clean = {
        description = "Clean this host when its system disk is almost full";
        unitConfig.ConditionUser = net.self.user;
        restartIfChanged = false;
        path = [ pkgs.coreutils ] ++ jobPath;
        serviceConfig = {
          Type = "oneshot";
          TimeoutStartSec = "infinity";
          SuccessExitStatus = "75"; # Busy with another Matrix job. Try again next minute.
        };
        script = ''
          set -euo pipefail
          # Only space used on the system filesystem can trigger cleanup.
          usage="$(LC_ALL=C df --output=pcent -- / | tail -n 1)"
          if [[ ! $usage =~ ^[[:space:]]*([1-9]?[0-9]|100)%$ ]]; then
            echo "Could not read disk usage for /" >&2
            exit 1
          fi
          used="''${BASH_REMATCH[1]}"
          cleaned="$XDG_RUNTIME_DIR/matrix-auto-clean"
          if (( used <= ${toString cfg.cleanAbovePercent} )); then
            if [[ -e $cleaned ]]; then rm -f -- "$cleaned"; fi
          elif [[ ! -e $cleaned ]]; then
            echo "System disk is $used% full. Running matrix clean on ${hostName}."
            MATRIX_AUTO_CLEAN=1 ${lib.getExe matrixApp} clean || {
              rc=$?
              if (( rc != 130 )); then exit "$rc"; fi
              echo "Stopped by hand. Waiting until usage drops before cleaning again."
            }
            touch "$cleaned"
          fi
        '';
      };
    })

    (lib.mkIf cfg.logger.enable {
      environment.systemPackages = [ loggerApp ];

      # Owned by the host user, not root: a root-owned folder inside the
      # user's home is an "unsafe path transition", and systemd-tmpfiles then
      # refuses to act on anything below it.
      systemd.tmpfiles.rules = [
        "d ${cfg.logger.directory} 0755 ${hostConfig.user.name} users -"
      ];

      systemd.services.matrix-logger = {
        description = "matrix-logger: file copies of selected journal identifiers";
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-journald.service" ];
        serviceConfig = {
          Type = "simple";
          ExecStart = "${loggerApp}/bin/matrix-logger";
          SyslogIdentifier = "matrix-logger";
          # A follower dying takes the unit down on purpose (see the script),
          # so restart is how it recovers.
          Restart = "on-failure";
          RestartSec = "10s";
        };
      };
    })
  ];
}
