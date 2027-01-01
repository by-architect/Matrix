# syncthing — keeps folders in sync between machines, with no web UI.
#
# How it works:
#   1. Each machine lists its own folders in its host file, by id, each at
#      its own path (matrix.machine.syncthing). A folder syncs between every
#      machine that lists the same id and that this one may reach and that
#      may reach it (matrix.machine.access in their host files): Syncthing
#      links two machines both ways, so a test phone, which reaches none of
#      the main machines, is no device of theirs, and their folders skip it.
#      The other machines' lists are read from their host files without
#      building them (../../helpers/machines.nix).
#   2. Each rebuild pushes the devices and folders into Syncthing, replacing
#      anything set by hand.
#   3. A small service turns Syncthing's journal into the repo's log records.
#   4. A phone (matrix.machine.system = "android" in its host file) imports
#      the same module in its host file, not in home-manager: Seraph runs
#      Syncthing there with the same devices, folders, cert and key (sent as
#      files only root can read). Seraph makes each folder's .stfolder and
#      takes its ignore patterns itself; the firewall ports and the journal
#      service are home-manager's only. Seraph's units see the phone's
#      storage as it was when they started: a folder is set up, and
#      Syncthing runs, only where that view has the folder's storage, never
#      on the bare folder an SD card is mounted on (storageShell below).
#   5. syncthing-guard follows the same network rules as the rsync pairs
#      (mobile-data-helper.nix). Data Saver pauses every device. On a
#      connection with a size limit, only folders over the limit wait.
#   6. `matrix sync pause` (sync-pause-helper.nix): on a computer Syncthing
#      stops, and its units do not start while the pause file is there; on
#      the phone, whose units Seraph cannot stop, syncthing-guard always runs
#      and pauses every device while the file is in its user's home.
#   7. The tailnet only: Syncthing listens on this machine's tailnet address
#      (a phone: 127.0.0.1, where its Tailscale passes the tailnet's
#      connections on), finds each machine at its tailnet address, and uses
#      no local discovery, global discovery, relays or router port mapping,
#      so no other network can reach it and nothing about it is announced.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/syncthing ];
#              (a phone: in its own imports), with its identity and the devices:
#              services.syncthing = { deviceCert = …; deviceKey = …; deviceIds = { <name> = …; }; };
#              and its folders in the host file: matrix.machine.syncthing.<id> = { path = …; ignore = [ … ]; };
# Settings:    matrix.machine.syncthing (the folders, plain values in the host file); deviceIds,
#              deviceCert and deviceKey, in the host file from the vault
{ config, pkgs, lib, hostName, ... }:
let
  cfg = config.services.syncthing;
  # This machine's data (its user), from its vault note host-<name> (../../helpers/host-data.nix).
  hostData = (import ../../helpers/host-data.nix { }).${hostName} or { };
  # Every machine's matrix.machine, from its host file (../../helpers/machines.nix): this one's kind (a phone
  # configured by Seraph, whether it may sync over mobile data) and folders, and the folders of the others.
  machines = import ../../helpers/machines.nix { };
  machine = machines.${hostName} or { system = "nixos"; syncthing = { }; };
  android = machine.system == "android";
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
  mobile = import ../../helpers/mobile-data-helper.nix { inherit lib; };
  network = mobile.policy {
    # services.syncthing.mobileData overrides the default for this machine.
    # A named hotspot has its own rules, read from the phone's host file.
    machine = machine // {
      consumableNetwork = true;
      sync = (machine.sync or { }) // { continueOnMobileData = cfg.mobileData; };
    };
  };
  net = (import ../../helpers/network-helper.nix { }).forHost hostName;
  pause = import ../../helpers/sync-pause-helper.nix { };

  configConverter = import ../../helpers/config-converter.nix { inherit lib; };
  # A text from the vault: one string, or a list of lines.
  text = lib.types.either lib.types.str (lib.types.listOf lib.types.str);

  currentHost = hostName;

  # This host's own cert/key, materialized so Syncthing keeps the same
  # identity across reinstalls instead of generating a new one each time.
  syncthingCert = pkgs.writeText "syncthing-cert.pem" (configConverter.asText cfg.deviceCert);
  syncthingKey = pkgs.writeText "syncthing-key.pem" (configConverter.asText cfg.deviceKey);

  # The address and port Syncthing answers on (7. above): the tailnet address
  # here, 127.0.0.1 on a phone.
  syncPort = 22000;
  listenIp = if android then net.localhost else net.self.ip;
  addressesAt = ip: [ "tcp://${ip}:${toString syncPort}" "quic://${ip}:${toString syncPort}" ];

  # Every known device this one is linked with both ways (net.peers: their
  # access, 1. above): its id, and its tailnet address as the only place to
  # find it (no discovery). allowedNetworks is emptied of what an older guard
  # set.
  peerDevices = lib.mapAttrs
    (name: id: {
      inherit id;
      addresses = addressesAt net.hosts.${name}.ip;
      allowedNetworks = [ ];
    } // lib.optionalAttrs network.active {
      # Each build leaves them paused, so nothing syncs until
      # syncthing-guard has looked at the network.
      paused = true;
    })
    (lib.filterAttrs (name: _: name != currentHost && net.peers ? ${name}) cfg.deviceIds);

  # This machine's folders (matrix.machine.syncthing in its host file): its id as name, its path here, and
  # what it leaves out here.
  myFolders = lib.mapAttrsToList
    (id: folder: {
      name = id;
      inherit (folder) path;
      ignore = folder.ignore or [ ];
      requireMount = folder.requireMount or "";
      fatDrive = folder.fatDrive or false;
    })
    (machine.syncthing or { });

  # The machines a folder syncs with: every peer (both may reach each other, 1. above) whose host file lists
  # the same id. Each needs its device id in deviceIds.
  sharersOf = folder: map
    (peer:
      if cfg.deviceIds ? ${peer} then peer
      else throw "syncthing: ${peer} lists the folder ${folder.name} too (matrix config ${peer} main/matrix, machine.syncthing), but ${currentHost} has no device id for it: add ${peer} to services.syncthing.deviceIds in matrix config ${currentHost} matrix/home/syncthing (from the vault: syncthing-${peer}).")
    (builtins.filter (peer: (machines.${peer}.syncthing or { }) ? ${folder.name}) (builtins.attrNames net.peers));
  folderPaths = lib.escapeShellArgs (map (folder: folder.path) myFolders);

  # The phone's storage as one of its units sees it. Seraph runs each unit in
  # a view of the phone's mounts as they were when it started, and a view
  # takes no mount made after it: one made at boot before the storage was
  # mounted, or kept while Android's storage restarted, has only the bare
  # folders the SD card and the shared storage are mounted on, in RAM
  # (tmpfs), or a dead mount. A folder is on the storage when the nearest
  # part of its path that is there is not RAM; init's view (/proc/1/root)
  # has the storage as it is now.
  storageShell = ''
    # Whether folder $2 is on the storage in the view whose root is $1 ("":
    # this one). A root that cannot be read has none.
    on_storage() {
      local dir=$2 fs
      while [ "$dir" != / ] && [ ! -e "$1$dir" ]; do dir=$(dirname "$dir"); done
      fs=$(stat -f -c %T "$1$dir" 2> /dev/null) && [ "$fs" != tmpfs ]
    }
    # The first folder that init's view has on the storage and the view
    # whose root is $1 has not.
    stale_folder() {
      local path
      for path in ${folderPaths}; do
        if on_storage /proc/1/root "$path" && ! on_storage "$1" "$path"; then
          echo "$path"
          return 0
        fi
      done
      return 1
    }
  '';

  foldersConfig = builtins.listToAttrs (map
    (folder: {
      name = folder.name;
      value = {
        inherit (folder) path;
        devices = sharersOf folder;
      } // lib.optionalAttrs (android && folder.ignore != [ ]) {
        # The phone has no home-manager to write .stignore: Seraph sends them.
        ignorePatterns = folder.ignore;
      } // lib.optionalAttrs folder.fatDrive {
        # exFAT and FAT keep no permissions and round file times: neither is a change.
        ignorePerms = true;
        modTimeWindowS = 2;
      };
    })
    myFolders);
  # Syncthing's API, as the init units reach it: over a socket (Seraph's
  # "unix://…" default, or a path on home-manager), or an address.
  apiUrl = path:
    if lib.hasPrefix "unix://" cfg.guiAddress
    then "--unix-socket ${lib.escapeShellArg (lib.removePrefix "unix://" cfg.guiAddress)} http://syncthing.local${path}"
    else if lib.hasPrefix "/" cfg.guiAddress
    then "--unix-socket ${lib.escapeShellArg cfg.guiAddress} http://syncthing.local${path}"
    else "http://${cfg.guiAddress}${path}";

  # This machine's files, in the functions the loop below uses:
  #   apikey      Syncthing's API key, from its config.xml
  #   pause_file  the file `matrix sync pause` leaves in the user's home
  hostShell =
    if android then ''
      size_state=${lib.escapeShellArg cfg.configDir}/matrix-mobile-pauses
      apikey() { sed -n 's:.*<apikey>\(.*\)</apikey>.*:\1:p' ${lib.escapeShellArg cfg.configDir}/config.xml 2>/dev/null || true; }
      # Root runs this; the file is in the login user's home (/home/<user>, Seraph's).
      pause_file=${lib.escapeShellArg "${config.users.users.${hostData.user.name}.home}/${pause.file}"}
      ${storageShell}
      # A Syncthing whose view lost a folder's storage (storageShell) sees the
      # folder missing until it starts again: it is told to restart, at most
      # every 10 minutes, and Seraph starts it again in a fresh view.
      restarted=0
      view_check() {
        local pid path now
        pid="$(pgrep -x syncthing | head -n 1)"
        [ -n "$pid" ] && [ -e "/proc/$pid/root/" ] || return 0
        path="$(stale_folder "/proc/$pid/root")" || return 0
        now="$(date +%s)"
        [ $((now - restarted)) -ge 600 ] || return 0
        restarted=$now
        echo "Syncthing's view of the phone has not got $path, mounted after it started: restarting it in a fresh one"
        st -X POST ${apiUrl "/rest/system/restart"} > /dev/null || true
      }
    '' else ''
      size_state="''${XDG_STATE_HOME:-$HOME/.local/state}/syncthing/matrix-mobile-pauses"
      pause_file="$HOME/${pause.file}"
      # Where home-manager's Syncthing keeps its config.xml.
      apikey() {
        for dir in "''${XDG_STATE_HOME:-$HOME/.local/state}/syncthing" "''${XDG_CONFIG_HOME:-$HOME/.config}/syncthing"; do
          if [ -e "$dir/config.xml" ]; then
            sed -n 's:.*<apikey>\(.*\)</apikey>.*:\1:p' "$dir/config.xml" 2>/dev/null || true
            return 0
          fi
        done
      }
      # Only Seraph's units see the storage as it was when they started.
      view_check() { :; }
    '';

  # A device pause stops network traffic but keeps folder indexes available.
  # Check pending work before the first resume and then at each poll, as
  # newly connected peers may announce more changes.
  guardLoop = hostShell + ''
    st() { curl -sSf --max-time 10 -H "X-API-Key: $key" "$@"; }

    ${import ./size-guard.nix { inherit apiUrl; }}

    while true; do
      reason=""
      NETWORK_POLICY=free
      if [ -e "$pause_file" ]; then
        reason="matrix sync pause"
      else
        ${network.script}
        case "$NETWORK_POLICY" in
          saver) reason="Data Saver is on" ;;
          blocked) reason="restricted metered connection" ;;
          unknown) reason="could not check the network policy" ;;
        esac
      fi

      # Syncthing may be starting, restarting or stopped: then try again later.
      key="$(apikey)"
      [ -z "$key" ] || view_check
      if [ -n "$key" ] \
        && me="$(st ${apiUrl "/rest/system/status"} | jq -er .myID)" \
        && devices="$(st ${apiUrl "/rest/config/devices"})"; then
        if [ -z "$reason" ] && ! check_folders; then
          reason="could not check pending transfers"
        fi
        if [ -n "$reason" ]; then
          if jq -e --arg me "$me" 'any(.[]; .deviceID != $me and (.paused | not))' <<<"$devices" > /dev/null; then
            st -X POST ${apiUrl "/rest/system/pause"} > /dev/null && echo "Syncthing paused: $reason"
          fi
        elif jq -e --arg me "$me" 'any(.[]; .deviceID != $me and .paused)' <<<"$devices" > /dev/null; then
          st -X POST ${apiUrl "/rest/system/resume"} > /dev/null && echo "Syncthing resumed over the tailnet"
        fi
      fi
      sleep 5
    done
  '';

  # Turns Syncthing's journal into the repo's own log records. It must run as
  # the user: Syncthing writes to the user's journal, not root's.
  syncthingLogTailer = printer.mkApp {
    name = "matrix-syncthing-log-tailer";
    description = "Turn Syncthing's journal into matrix sync events.";
    usage = "matrix-syncthing-log-tailer   (run by matrix-syncthing-log-tailer.service)";
    runtimeInputs = with pkgs; [ systemd gnugrep coreutils ];
    preamble = ''
      MATRIX_LOG_HOST="${currentHost}"
    '';
    text = ''
      # Started by its unit, with no arguments. Asked for help, it says what
      # it is instead of following the journal.
      if help_wanted "$@"; then help_output; exit 0; fi

      emit() {
        log_output --journal --tag matrix-syncthing \
          --service syncthing \
          --command sync \
          --status "$1" \
          --name "$2" \
          --source "''${3:-}" \
          --target "''${4:-}" \
          --log "''${5:-}"
      }

      # Syncthing names each file it could not sync on its own line ("Failed
      # to sync (path=… error=…)"), just before the line saying the folder
      # failed. Those are kept per folder, so the folder's record says which
      # files and why, instead of a guess.
      declare -A reasons=() waiting=()
      journalctl --user -f -n 0 -u syncthing --no-hostname -o cat 2>/dev/null |
      while IFS= read -r line; do
        folder=""
        case "$line" in
          *"Failed to sync (path="*)
            folder="$(printf '%s' "$line" | grep -oP 'folder\.id=\K\S+' || true)"
            [ -n "$folder" ] || continue
            path="$(printf '%s' "$line" | grep -oP 'path=\K"[^"]+"|path=\K\S+' | tr -d '"' || true)"
            error="$(printf '%s' "$line" | grep -oP 'error="\K[^"]+' || true)"
            error="''${error#syncing: }"
            case "$error" in
              # Only a device that is offline has the newest copy: nothing is
              # wrong here, it comes when that device is back.
              *"no connected device has the required version"*) ;;
              # A folder removed on another machine that still holds files
              # not synced here (ignored, or changed since): Syncthing will
              # not delete those, so this repeats until someone does.
              *"deleted on a remote device but"*)
                error="deleted on another machine, but here it still holds files that are not synced (ignored or changed); delete or keep it by hand"
                waiting[$folder]=no ;;
              *"pull: no such file"*)
                error="it changed or went away while it was being copied"
                waiting[$folder]=no ;;
              *) waiting[$folder]=no ;;
            esac
            [ -n "''${waiting[$folder]:-}" ] || waiting[$folder]=yes
            reasons[$folder]="''${reasons[$folder]:+''${reasons[$folder]}; }$path: $error"
            ;;
          *"Synced file"*)
            folder="$(printf '%s' "$line" | grep -oP 'folder\.id=\K\S+')"
            file="$(printf '%s' "$line" | grep -oP 'file\.name=\K"[^"]+"|file\.name=\K\S+' | tr -d '"')"
            emit success "$folder" "$file" ""
            ;;
          *"Folder failed to sync"*)
            folder="$(printf '%s' "$line" | grep -oP 'folder\.id=\K\S+')"
            retry="$(printf '%s' "$line" | grep -oP 'wait=\K[^ )]+' || true)"
            why="''${reasons[$folder]:-}"
            if [ -z "$why" ]; then
              emit fail "$folder" "" "" "Syncthing could not sync every file of this folder and did not say which; it tries again''${retry:+ in $retry}"
            elif [ "''${waiting[$folder]:-}" = yes ]; then
              emit warn "$folder" "" "" "waiting for a device that is offline, the only one with the newest copy of: ''${why//: no connected device has the required version of this file/}"
            else
              emit fail "$folder" "" "" "''${why:0:600} — Syncthing tries again''${retry:+ in $retry}"
            fi
            unset "reasons[$folder]" "waiting[$folder]"
            ;;
          *"Folder is in error state"*)
            folder="$(printf '%s' "$line" | grep -oP 'folder=\K\S+')"
            emit fail "$folder" "" "" "$(printf '%s' "$line" | grep -oP 'error="\K[^"]+' || printf 'folder is in an error state')"
            ;;
        esac
      done
    '';
  };
in
{
  imports = lib.optional (!android) ../../../modules/home-manager/firewall.nix;   # networking.firewall, opened by the system (none on a phone)
  options.services.syncthing = {
    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Open Syncthing's port, 22000 (TCP and QUIC), on every network card.

        Off: Syncthing answers on the tailnet only, which the firewall
        already trusts (tailscale0), and local discovery (21027) is off.
      '';
    };

    mobileData = lib.mkOption {
      type = lib.types.bool;
      default = mobile.allowed machine;
      defaultText = lib.literalExpression ''true, unless this machine's matrix.machine says consumableNetwork = true and sync.continueOnMobileData = false'';
      description = ''
        Whether Syncthing may sync over mobile data.

        false pauses devices on mobile or metered networks. A named hotspot
        follows its phone's rules. Data Saver and mobile size limits apply
        even when mobile data is allowed. Guarded devices start paused.

        Its default is the rule the rsync pairs follow too
        (services.sync-backup-manager), so a machine keeps one rule for both.
      '';
    };

    deviceIds = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      example = { mjolnir = "ABCDEFG-…"; };
      description = ''
        Every machine's Syncthing device ID, by its name.

        This host links with the ones that are its peers (both may reach each
        other: matrix.machine.access in their host files); every machine it
        shares a folder with needs its id here. Private: set it in the host
        file from the vault.
      '';
    };

    deviceCert = lib.mkOption {
      type = text;
      description = ''
        This machine's Syncthing certificate (cert.pem), which its device ID comes from.

        Kept, so a reinstall is the same device. Private: set it in the host
        file from the vault.
      '';
    };

    deviceKey = lib.mkOption {
      type = text;
      description = "This machine's Syncthing private key (key.pem). Private: set it in the host file from the vault.";
    };
  };

  config = {
    services.syncthing = {
      enable = true;
      overrideDevices = true;
      overrideFolders = true;

      # home-manager takes a file's path; Seraph takes the PEM itself and
      # sends it to the phone (which builds nothing) as a file only root reads.
      cert = if android then syncthingCert.text else "${syncthingCert}";
      key = if android then syncthingKey.text else "${syncthingKey}";

      settings = {
        devices = peerDevices;
        folders = foldersConfig;
        # The tailnet only (7. above).
        options = {
          listenAddresses = addressesAt listenIp;
          localAnnounceEnabled = false;
          globalAnnounceEnabled = false;
          relaysEnabled = false;
          natEnabled = false;
        };
      };
    };
  } // lib.optionalAttrs (!android) {
    # Prepare local folders first, even if a mounted drive later fails a write.
    home.activation.matrixSyncthingFolders =
      lib.hm.dag.entryAfter [ "writeBoundary" ] (import ./folders.nix {
        inherit pkgs lib;
        folders = builtins.filter (folder: folder.requireMount == "") myFolders
          ++ builtins.filter (folder: folder.requireMount != "") myFolders;
      });

    # A home-manager module cannot open the firewall itself; the host file
    # opens what is listed here.
    networking.firewall = lib.mkIf cfg.openFirewall {
      allowedTCPPorts = [ 22000 ];
      allowedUDPPorts = [ 22000 21027 ];
    };

    systemd.user.services.matrix-syncthing-log-tailer = {
      Unit = {
        Description = "Matrix sync log: tail Syncthing events into the structured sync log";
        After = [ "syncthing.service" ];
      };
      Install.WantedBy = [ "default.target" ];
      Service = {
        Type = "simple";
        ExecStart = "${syncthingLogTailer}/bin/matrix-syncthing-log-tailer";
        SyslogIdentifier = "matrix-syncthing";
        Restart = "on-failure";
        RestartSec = "10s";
      };
    };

    # Paused by `matrix sync pause`: Syncthing does not start, through
    # rebuilds and restarts, until `matrix sync resume` starts it again.
    systemd.user.services.syncthing.Unit.ConditionPathExists = pause.unitCondition;
    systemd.user.services.syncthing-init.Unit.ConditionPathExists = pause.unitCondition;

    systemd.user.services.syncthing-guard = lib.mkIf network.active {
      Unit = {
        Description = "Syncthing network and transfer size checks";
        After = [ "syncthing.service" "syncthing-init.service" ];
      };
      Install.WantedBy = [ "default.target" ];
      Service = {
        ExecStart = "${pkgs.writeShellScript "syncthing-guard" ''
          PATH=${lib.makeBinPath (with pkgs; [ curl jq gnused gawk coreutils networkmanager openssh ])}:$PATH
          ${guardLoop}
        ''}";
        SyslogIdentifier = "matrix-syncthing";
        Restart = "always";
        RestartSec = "10s";
      };
    };
  } // lib.optionalAttrs android {
    # Seraph's syncthing-init makes each folder and its .stfolder marker
    # (mkdir -p) once the folder's parent is there, and a view without the
    # storage (storageShell) has the bare folder the SD card is mounted on:
    # there it made an empty Music folder in RAM with a marker, Syncthing
    # synced against it and MPD played from it (2026-11-03). So init sets up
    # nothing while a folder's storage is missing from its view, and
    # Syncthing does not start in a view that has not got storage the phone
    # has: Seraph starts it again 10 s later, in a fresh one.
    systemd.services.syncthing-init.preStart = lib.mkBefore (storageShell + ''
      for path in ${folderPaths}; do
        on_storage "" "$path" && continue
        echo "syncthing-init: $path is not on the phone's storage in this view (the SD card out, or not mounted yet): no folders set up this time"
        exit 1
      done
    '');
    systemd.services.syncthing.preStart = lib.mkBefore (storageShell + ''
      if path="$(stale_folder "")"; then
        echo "syncthing: $path is on the phone's storage, but not in this view: starting again in a fresh one"
        exit 1
      fi
    '');

    # Always on the phone: Seraph cannot stop a unit, so a pause is this
    # guard's to hold.
    systemd.services.syncthing-guard = {
      description = "Syncthing manual pause, Data Saver and transfer size checks";
      wantedBy = [ "multi-user.target" ];
      after = [ "syncthing.service" "syncthing-init.service" ];
      wants = [ "syncthing.service" ];
      # It watches a Syncthing that waits for its folders' storage (Seraph's RequiresMountsFor): it waits with it,
      # instead of failing to reach it every few seconds until the phone is first unlocked.
      unitConfig.RequiresMountsFor = map (folder: folder.path) myFolders;
      path = with pkgs; [ curl jq gnused coreutils ];
      serviceConfig = {
        Restart = "always";
        RestartSec = 10;
      };
      script = guardLoop;
    };
  };
}
