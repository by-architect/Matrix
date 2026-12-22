# fct-watch — logs file changes made by any program, not only your shell.
#
# How it works:
#   1. Kernel audit rules report each create, delete, rename and link under
#      the watched folders, whoever does it (services, scripts, containers).
#   2. A small program reads the reports, skips ignored paths and programs,
#      merges bursts, and writes one fct-style JSON record per change.
#   3. It only watches: no command behaves any differently.
# Why audit, not fanotify: audit hands over who did it (user, program, full
# command line) in the same event; fanotify gives only a process id.
#
# Use it:      import it in a host: imports = [ …/matrix/system/fct-watch ];
# Read it:     matrix log file-watch
{ config, pkgs, lib, ... }:

let
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;   # every machine's address; net.self is this one
  cfg = config.services.fct-watch;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  hostName = config.networking.hostName;
  user = net.self.user;
  home = net.self.home;
  logDir = builtins.dirOf cfg.logPath;

  # "~/x" means the home folder, so one default list suits every host.
  expandHome = p:
    if p == "~" then home
    else if lib.hasPrefix "~/" p then home + lib.removePrefix "~" p
    else p;

  # This service's own log is always skipped, whatever `ignore` says:
  # logging its own writes would feed itself.
  ignoreList = map expandHome (cfg.ignore ++ cfg.extraIgnore)
    ++ [ cfg.logPath "${cfg.logPath}.*" ];

  isGlob = p: lib.any (c: lib.hasInfix c p) [ "*" "?" "[" ];
  insideWatched = p: lib.any (w: p == w || lib.hasPrefix "${w}/" p) cfg.paths;

  # Plain folders (no wildcard) inside a watched folder are also skipped in
  # the kernel, so their churn never becomes an event at all.
  kernelSkip = lib.filter (p: lib.hasPrefix "/" p && !(isGlob p) && insideWatched p)
    (map expandHome (cfg.ignore ++ cfg.extraIgnore));

  configFile = pkgs.writeText "fct-watch.json" (builtins.toJSON {
    host = hostName;
    inherit user home;
    inherit (cfg) paths ignoreCommands logPath burstSeconds maxRecordsPerMinute maxBytes;
    ignore = ignoreList;
    key = "fct-watch";
  });

  reader = pkgs.writers.writePython3Bin "fct-watch"
    {
      # Long lines are a readability choice here, not a bug.
      flakeIgnore = [ "E501" ];
    }
    (import ./fct-watch-script.nix { });

  rules = printer.mkApp {
    name = "fct-watch-rules";
    description = "Load or remove the kernel audit rules fct-watch reads.";
    usage = "fct-watch-rules add|remove";
    runtimeInputs = with pkgs; [ audit coreutils ];
    preamble = ''
      KEY="fct-watch"
      WATCH_DIRS=(${lib.escapeShellArgs cfg.paths})
      SKIP_DIRS=(${lib.escapeShellArgs kernelSkip})
    '';
    text = import ./rules-script.nix { };
  };
in
{
  options.services.fct-watch = {
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "The built reader and rule loader.";
    };

    paths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ home ];
      defaultText = lib.literalExpression "[ <the main user's home folder> ]";
      example = [ "/home/sam" "/mnt/local-storage" ];
      description = ''
        Folders to watch, with everything inside them.

        A folder that does not exist when the service starts is skipped,
        with a line in `journalctl -u matrix-fct-watch`.
      '';
    };

    ignore = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        # Caches and the trash: churn nobody reads.
        "~/.cache"
        "~/.local/share/Trash"
        # Browser profiles.
        "~/.mozilla"
        "~/.zen"
        "~/.librewolf"
        "~/.config/chromium"
        "~/.config/google-chrome"
        "~/.config/BraveSoftware"
        "~/.local/share/qutebrowser"
        # Browser and Electron caches inside any app folder.
        "*/Cache*"
        "*/Code Cache"
        "*/GPUCache"
        "*/DawnCache"
        "*/GrShaderCache"
        "*/ShaderCache"
        # Package-manager caches.
        "~/.npm"
        "~/.cargo/registry"
        "~/.cargo/git"
        "~/go/pkg"
        "~/.gradle"
        "~/.m2"
        "~/.nuget"
        "~/.pub-cache"
        # Claude Code's own state.
        "~/.claude"
        "~/.claude.json*"
        # Syncthing's database, old versions, temp files and conflict copies.
        "~/.local/state/syncthing"
        "*/.stversions"
        "*/.syncthing.*.tmp"
        "*.sync-conflict-*"
        # Git's own bookkeeping. The files git changes in a folder, and the
        # .git folder itself appearing or going, are still logged.
        "*/.git/*"
        # Temp files, editor swap and backup files, database journals.
        "*.tmp"
        "*.swp"
        "*.swo"
        "*.swx"
        "*~"
        "*.db-journal"
        "*.db-wal"
        "*.db-shm"
        "*.sqlite-journal"
        "*.sqlite-wal"
        "*.sqlite-shm"
        # Every host's file-watch log. When logs are synced between hosts,
        # logging the copy would make the hosts log each other forever.
        "*-file_watch.json*"
      ];
      description = ''
        Paths to skip. `~/` is the home folder; `*` matches anything.

        A pattern that names a folder also skips everything inside it.
        Plain folders (no `*`) are skipped inside the kernel too, which
        saves work. A move is still logged when only one side is skipped.
        This service's own log is always skipped. Add host-specific
        paths with `extraIgnore` so these defaults stay.
      '';
    };

    extraIgnore = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "~/Storage/Data/AppData" ];
      description = ''
        More paths to skip, added to `ignore`.

        Same patterns as `ignore`. Use it for a host's own busy folders,
        like the data folders Docker containers write to.
      '';
    };

    ignoreCommands = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "syncthing" ];
      description = ''
        Programs whose changes are not logged.

        Matched against the `command` shown in the log, and also against
        the raw program name and the executable's file name.
      '';
    };

    logPath = lib.mkOption {
      type = lib.types.str;
      default = "${home}/.local/share/matrix/${hostName}-file_watch.json";
      defaultText = lib.literalExpression
        ''"''${homeDirectory}/.local/share/matrix/''${hostName}-file_watch.json"'';
      description = ''
        Where the log is written, one JSON record per line.

        Owned by the host's user. List it in the host file's
        matrix.machine.logs.logPaths as "file-watch" to read it with
        `matrix log file-watch`.
      '';
    };

    burstSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = ''
        Changes this close together count as one burst.

        A burst by one program in one folder becomes a single record whose
        `total` is the number of files. A long burst still writes a record
        every 30 seconds.
      '';
    };

    maxRecordsPerMinute = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = ''
        Most records written per minute.

        Past this, records are counted instead of written, and one warn
        record says how many were skipped.
      '';
    };

    maxBytes = lib.mkOption {
      type = lib.types.ints.positive;
      default = 16 * 1024 * 1024;
      description = ''
        Log size that starts a new file.

        The full file is renamed to `<logPath>.1`, replacing the older one,
        so the log never uses more than twice this much disk.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = config.security.audit.enable == true;
        message = ''
          services.fct-watch needs the kernel audit system on and
          unlocked: security.audit.enable must be true (not false, not "lock").
          It loads and removes its own rules while it runs.
        '';
      }
      {
        assertion = cfg.paths != [ ] && lib.all (lib.hasPrefix "/") cfg.paths;
        message = "services.fct-watch.paths must be absolute folder paths, and at least one.";
      }
    ];

    services.fct-watch.package = pkgs.symlinkJoin {
      name = "fct-watch";
      paths = [ reader rules ];
    };

    # auditd is the kernel's main reader. Without it the kernel also prints
    # every record into the kernel log, which floods dmesg and the journal.
    security.auditd.enable = true;
    # auditd keeps its own copy in /var/log/audit. Its default never
    # rotates, so it would grow until the disk is nearly full; 3 x 8 MB.
    security.auditd.settings = {
      max_log_file = lib.mkDefault 8;
      num_logs = lib.mkDefault 3;
      max_log_file_action = lib.mkDefault "rotate";
    };
    # Room for bursts (a big rm or git clone) before anything is dropped.
    security.audit.backlogLimit = lib.mkDefault 8192;
    # When the queue is full, drop records rather than pause the program
    # making the change: an observer must never slow anything down.
    security.audit.rules = [ "--backlog_wait_time 0" ];

    # journald would store every raw audit record too, pushing everything
    # else out of the journal. The audit log and this service keep them.
    systemd.sockets.systemd-journald-audit.enable = lib.mkDefault false;

    systemd.tmpfiles.rules = [
      "d ${logDir} 0755 ${user} users -"
    ];

    systemd.services.matrix-fct-watch = {
      description = "fct-watch: log file changes made by any program";
      wantedBy = [ "multi-user.target" ];
      wants = [ "auditd.service" ];
      after = [ "auditd.service" "audit-rules-nixos.service" "systemd-tmpfiles-setup.service" ];
      # NixOS clears every audit rule whenever it reloads its own, so reload
      # ours right after.
      partOf = [ "audit-rules-nixos.service" ];
      # The rules are loaded here rather than in security.audit.rules: a
      # folder must exist when its rule loads, NixOS loads its rules before
      # /home is mounted, and one failing rule stops all the rules after it.
      unitConfig.RequiresMountsFor = cfg.paths ++ [ logDir ];

      serviceConfig = {
        Type = "simple";
        # "+": loading audit rules needs full root.
        ExecStartPre = "+${cfg.package}/bin/fct-watch-rules add";
        ExecStart = "${cfg.package}/bin/fct-watch --config ${configFile}";
        ExecStopPost = "+${cfg.package}/bin/fct-watch-rules remove";
        SyslogIdentifier = "matrix-fct-watch";
        Restart = "on-failure";
        RestartSec = "10s";

        # Starts as root only to open the kernel's audit feed, then drops to
        # the host user before reading anything; the log is the user's.
        CapabilityBoundingSet = [ "CAP_AUDIT_READ" "CAP_NET_ADMIN" "CAP_SETUID" "CAP_SETGID" ];
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ReadWritePaths = [ "-${logDir}" ];
        PrivateTmp = true;
      };
    };
  };
}
