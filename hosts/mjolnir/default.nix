{ config, pkgs, lib, inputs, system, pkgs-unstable, hostName, ... }:

# mjolnir — the home server.
#
# This file says what this machine runs: every module imported below is on,
# and the settings after the imports change only what this machine wants
# different from a module's defaults. "Every machine" below holds what all
# the machines have (the main user from the vault's matrix-login-mjolnir, Istanbul
# time, English with Turkish date/number formats, Turkish keyboard,
# systemd-boot, home-manager); hosts/TEMPLATE.nix starts a new machine with
# the same.
#
# Personal account selectors and service lists come from the vault.
# Sync pairs and logs shared with other machines live under matrix.machine.
#
# Every module, with its settings: hosts/TEMPLATE.nix.

let
  net = (import ../../matrix/helpers/network-helper.nix { }).forHost "mjolnir";
  user = vault."matrix-login-mjolnir".user;   # the main user: the name of its login item in the vault
  home = "/home/${user}";
  me = vault."matrix-host-mjolnir";   # this machine's data: its vault note (setup-vault-hosts.sh makes it)
  hostData = import ../../matrix/helpers/host-data.nix { };   # every machine's data, from their vault notes
  vault = import ../../matrix/helpers/vault.nix { };   # the vault: vault.<item>.<field> (matrix vault list)
  homeOf = machine: "/home/${hostData.${machine}.user.name}";   # another machine's home, from its vault note
  private = import ../../matrix/helpers/private-settings.nix { inherit vault; };
  # Mailbox aliases stay stable so existing rooms and archives keep their names.
  mailbox = item:
    let v = vault.${item}; password = v.key or v.password; in {
      address = v.mail;
      imap = { host = v.imapHost; port = v.imapPort; ssl = v.imapSsl; username = v.mail; inherit password; };
      smtp = { host = v.smtpHost; port = v.smtpPort; starttls = v.smtpStarttls; username = v.mail; inherit password; };
    };
  mailboxes = builtins.mapAttrs (_: mailbox) private.accounts.mailboxes;
  admin = vault."matrix-server-admin".user;   # the home server's admin account
  # The Mega disk (/mnt/cloud-mega, and rclone.conf): these Mega logins as one disk.
  megaDisk = [{
    title = "mega";
    type = "mega";
    vault = private.accounts.cloudItems;
  }];
  # The Mega disk's rclone sections and the disks they make up (matrix/helpers/cloud-helper.nix reads the logins
  # from the vault), for the system mounts and the user's rclone.conf.
  cloud = import ../../matrix/helpers/cloud-helper.nix { rclone = megaDisk; };

  # Where every server app keeps its data.
  serverData = app: "${home}/Storage/Data/AppData/server/${app}";

  projectsSubdir = "Storage/Projects";
  # Only share local connections enabled by the mail and Nextcloud modules.
  managerSockets = lib.filter (name: builtins.hasAttr name config.systemd.sockets)
    [ "matrix-synapse-mail" "matrix-nextcloud-tasks" ];
  managerSocketDir = name: if builtins.elem name managerSockets then
    builtins.dirOf (builtins.head config.systemd.sockets.${name}.listenStreams) else null;

  # The music library (Artists/, playlists/): on the local-storage drive, not the home disk it outgrew. Syncthing
  # keeps it the same as the phone's (matrix.machine.syncthing: music), and `sm` installs into it.
  musicLibrary = "/mnt/local-storage/Storage/Voice/Music";
in
{
  imports = [
    /etc/nixos/hardware-configuration.nix   # this machine's disks (nixos-generate-config)

    # ── Every machine ───────────────────────────────────────────────────────
    ../../modules/system/rules/sudo-rules.nix   # optional command sets from the vault
    ../../matrix/system/nx-vault                # the vault, fetched before every build (vault.<item> above)
    ../../matrix/system/machine.nix             # what kind of machine this is (matrix.machine below)

    # ── System apps ─────────────────────────────────────────────────────────
    # When memory and swap both run out, stop a build (Gradle is java) before
    # the machine freezes; never SSH, Tailscale, Docker or the databases.
    ../../modules/system/apps/earlyoom
    # The tailnet is the only way in (tailscale.tailnetOnly, on by default):
    # the firewall is on, nothing answers the home LAN, and Docker's published
    # ports answer over the tailnet and to containers only.
    ../../matrix/system/tailscale.nix

    # ── System services ─────────────────────────────────────────────────────
    # What the agent tools may do on this machine: status, files, logs,
    # backups, music installs (matrix-agent-host, reached over SSH with the
    # agent's own restricted key).
    ../../matrix/system/agent-host
    ../../modules/system/services/dpi-proxy        # gets Discord past the provider's filter, which blocks it by name
    ../../matrix/system/drive-automount  # the backup drive is mounted only while used (see below)
    ../../matrix/system/drive-owner      # the backup drive's owner (see below)
    ../../matrix/system/drive-recover    # remounts the USB disk when it stops answering (see below)
    ../../matrix/system/fct-watch        # log file changes made by any program (matrix log file-watch)
    # ../../matrix/system/log-reporter   # off: it posts to synapse/logs.nix, which no host runs; synapse/matrix.nix posts these instead
    ../../matrix/system/matrix           # the `matrix` command
    ../../matrix/system/security-manager # starts, wrong passwords, logins not yours, devices on the network
    # Its speakers play another machine's sound, and its sound plays on
    # another machine (matrix voice). Put its speakers' output in
    # services.snapcast.speaker.output when they are not the default one.
    ../../modules/system/services/snapcast
    ../../matrix/system/ssh-link         # keeps the SSH links to the other machines alive
    ../../matrix/system/storage-watch    # how full every disk is; a low one is a warning (matrix log storage)
    ../../matrix/system/ssh.nix            # SSH server + /mnt/ssh-<machine> folders
    ../../modules/system/mounts/cloud.nix          # rclone accounts at /mnt/cloud-<name>; a group of them is one disk (the -to-mega pairs write there)

    # ── Hardware ────────────────────────────────────────────────────────────
    ../../modules/system/hardware/common/desktop.nix   # sound, Bluetooth, SSD trim
    ../../modules/system/hardware/common/btrfs.nix     # weekly balance of the btrfs disk (/, /home, /nix)
    # Compressed swap in RAM, so an APK build fits next to the servers: their
    # idle memory shrinks to about a third instead of the build being stopped.
    ../../modules/system/hardware/common/zram.nix
    ../../modules/system/hardware/nvidia.nix           # GTX 1650, for Ollama on the GPU

    # ── Server apps ─────────────────────────────────────────────────────────
    # Ports: nextcloud 8001, karakeep 8003, metabase 8004, rsshub 8007,
    # synapse 8008 (+443 via Tailscale), ntfy 8009 (+8443), stemdeck 8011,
    # agent tools 8012, voice 8013, openshell 8016, cliproxyapi 8017, t3code 3773,
    # vaultwarden 8222 (+443/vault via Tailscale), netdata 19999.
    #
    # Every AI here goes through CLIProxyAPI (the Claude subscription, below).
    # When its limit is used up, the background jobs (oracle, room-analyzer)
    # wait for the reset; the assistant and voice say "limit reached".
    #
    # Tools for the agent (an MCP server on 8012, tailnet only): the web and
    # GitHub here, Nextcloud's and the chats' in their own files below
    # (nextcloud/agent-tools.nix, synapse/agent-tools.nix). Switch one off
    # with services.agentTools.tools.<name> = false (e.g. tools.web).
    ../../modules/server/agent-tools
    # ../../modules/server/anythingllm   # off since 2026-11-23: the agent (services.agent) replaced it
    # The "assistant" room: each message goes to the agent (Claude Haiku 5.5
    # at xhigh, with all of the agent tools; services.agent below).
    ../../modules/server/assistant
    # At 21:00, tomorrow's events from the calendars named below (reminders),
    # posted in the room "Reminders".
    ../../modules/server/assistant/reminders.nix
    # The Claude and ChatGPT (Codex) subscriptions, logged in by a browser
    # login each in its web panel (:8017/management.html), as an OpenAI-,
    # Claude- and Gemini-style API with tool calls, on 8017, tailnet and
    # containers only: http://<this machine>:8017/v1, with cliproxyapi.apiKey
    # from the vault as the bearer token. Codex (apps/codex below, and on the
    # laptop) asks it for the GPT models.
    ../../modules/server/cliproxyapi
    ../../modules/server/karakeep
    # RSS feeds into Karakeep, tagged "rss: <feed>" and "rss: <group>" (feeds
    # and groups: services.karakeep.rss below).
    ../../modules/server/karakeep/rss.nix
    ../../modules/server/metabase
    # ../../modules/server/netdata       # fixed to port 19999 by netdata itself
    ../../modules/server/nextcloud
    ../../modules/server/nextcloud/agent-tools.nix   # calendar, tasks, contacts, files and search as agent tools
    ../../modules/server/ntfy          # push notifications for Matrix apps
    # ../../modules/server/ollama        # local AI models, used through AnythingLLM
    # Claude Code and Codex on the subscriptions (through CLIProxyAPI: a
    # sandbox holds only a stand-in of its key), in OpenShell sandboxes that
    # reach only what their policy allows: `openshell sandbox create
    # --provider claude -- claude` or `--provider codex -- codex`, here or on
    # any machine that imports modules/system/apps/openshell (it fetches the
    # client certificate from here by itself).
    ../../modules/server/openshell
    ../../modules/server/planner       # an independent OpenShell service for Matrix and Nextcloud
    # T3 Code (desktop app, phone app, browser) driving Claude Code and
    # Codex, in its own OpenShell sandbox "t3": http://<this machine>:3773 on
    # the tailnet.
    # Pair each device once: `matrix vault create-key t3` puts a link into the vault.
    ../../modules/server/t3code
    ../../modules/server/oracle        # scheduled AI reports into Matrix rooms (tasks below)
    # Feeds for sites that have none: http://<this machine>:8007/<route>
    # (routes: docs.rsshub.app). Add them to services.karakeep.rss below like any
    # other feed, as plain http (it has no https): an Instagram page is
    # http://127.0.0.1:8007/instagram/user/<name>.
    ../../modules/server/rsshub
    # Stem separation in the browser. tailscaleServe gives it HTTPS, which
    # its audio mixer needs to work anywhere but on this machine.
    ../../modules/server/stemdeck
    # Speak to the same agent from the phone app (DicioAndroid): speech to
    # text (Whisper) and text to speech (Piper, Turkish and English) run here,
    # on 8013, tailnet only.
    ../../matrix/system/voice
    # The Bitwarden apps' server, tailnet only: https://<this machine's
    # tailnet name>/vault, next to Synapse on 443. Accounts: matrix-vaultwarden-users
    # in the vault (scripts/setup-server-vaultwarden-users.sh makes them).
    ../../modules/server/vaultwarden

    # ── Matrix homeserver and its bridges ──────────────────────────────────
    ../../modules/server/synapse
    ../../modules/server/synapse/whatsapp.nix
    ../../modules/server/synapse/signal.nix
    # Your Discord account (DMs and servers), through the DPI proxy (above).
    # Link it by starting a chat with its full ID, @discordbot:<server>
    # (search does not find bridge bots), and sending `login`.
    ../../modules/server/synapse/discord.nix
    # The texts of every phone Nixup configures (each runs
    # modules/android/services/sms-bridge): a room per conversation, and what
    # is written there sent from the phone. Invite @sms_<number> to a room to
    # text a new number. Takes over the KDE Connect bridge's rooms.
    ../../modules/server/synapse/sms.nix
    # Your LinkedIn messages. Link it by starting a chat with its full ID,
    # @linkedinbot:<server>, sending `login`, and pasting a LinkedIn request
    # copied from the browser as cURL (how: modules/server/synapse/linkedin.nix).
    ../../modules/server/synapse/linkedin.nix
    # Public GitHub and GitLab news (releases, tags, issues, stars…) in one
    # room, and single pull/merge requests followed closely ("follow"). Both
    # listed below (bridges.github).
    ../../modules/server/synapse/github.nix
    # Every new AI model on Artificial Analysis, one message each in the "AI
    # models" room: Intelligence score and rank, price, speed, latency (a Pro
    # key adds hallucination and tokens). It runs once its apiKey is set
    # (below, from the vault item artificialanalysis.ai).
    ../../modules/server/synapse/artificial-analysis.nix
    # Email: mail is pulled over IMAP (mail-fetch) and sent through Disroot.
    ../../modules/server/synapse/postmoogle.nix
    ../../modules/server/synapse/mail-fetch.nix
    # Every message, saved as JSON records (read from Postgres).
    ../../modules/server/synapse/message-log.nix
    # Links and files from chosen rooms, tagged "room: <name>" in Karakeep
    # (rooms below).
    ../../modules/server/synapse/karakeep-links.nix
    # A prompt per room, answered by Claude Haiku 5.5 through CLIProxyAPI
    # (rules below; SMS codes are switched off).
    ../../modules/server/synapse/room-analyzer.nix
    # Every chat (WhatsApp, Signal, SMS, LinkedIn, mail, …) as agent tools: unread
    # messages, reading, sending, email. As the admin account.
    ../../modules/server/synapse/agent-tools.nix
    # Every log of every machine (`matrix log`) in the room "Matrix": a
    # machine starting, a wrong password and a login that is not yours notify
    # at once, every time; other security and device trouble notifies; the
    # rest is quiet, a log that writes every minute comes every 10 minutes in
    # one message, and file changes (fct) come summed up once an hour. It runs
    # once its password is set (below, from the vault item matrix-bridge).
    ../../modules/server/synapse/matrix.nix
  ];

  networking.hostName = "mjolnir";

  # What kind of machine this is (matrix/system/machine.nix), in plain values: the flake and the
  # other machines read it straight from this file.
  matrix.machine = {
    system = "nixos";
    architecture = "x86_64";
    access = "all";   # the machines it may reach: every one
    batteryExist = false;
    consumableNetwork = false;
    sync = { continueOnMobileData = true; continueOnBattery = true; minBatteryPercent = 0; };
  };

  # ── What the other machines read ────────────────────────────────────────
  # Plain values in matrix.machine too: the other machines read them straight from this file, without building
  # it. homeOf: another machine's home (from its vault note).

  # Its Syncthing folders, by id (matrix/home/syncthing): a folder syncs between every machine that lists the
  # same id, each at its own path, and each leaves out what its own ignore says (its .stignore). Rebuild every
  # machine whose list changes.
  matrix.machine.syncthing = {
    # security-manager's device lists. Each machine writes only its own devices-<host>.json, so every machine
    # sees all devices without clashes.
    matrix-security-manager = { path = "${home}/.local/share/matrix/security-manager"; };
    # Obsidian is a folder of its own (below), which the phone shares too.
    documents = { path = "${home}/Storage/Documents/"; ignore = [ "/Obsidian" ]; };
    # The Obsidian vault, inside the documents (which leave it out) and on the phone's SD card. Each device
    # keeps its own open notes and pane layout (workspace files), so they never make conflict copies.
    obsidian = { path = "${home}/Storage/Documents/Obsidian"; ignore = [ "/.obsidian/workspace*.json" ]; };
    # The music library (musicLibrary, on the local-storage drive) and the phone's copy the phone's MPD plays.
    # Both ways: a song deleted on the phone goes from the library too. .sm-incoming: unfinished copies of the
    # old music mirror. requireMount: a rebuild sets the folder up only while the drive is mounted; fatDrive:
    # the drive is exFAT (no permissions, rounded file times).
    music = {
      path = musicLibrary;
      ignore = [ "/Artists/.sm-incoming" ];
      requireMount = "/mnt/local-storage";
      fatDrive = true;
    };
    # Each machine keeps its own Claude login: both refresh the same file and every refresh made a conflict
    # copy of it.
    claude = { path = "${home}/.claude/"; ignore = [ "/.credentials.json" ]; };
    # Every project, without its branches and its cloned reference repos: each branch folder is a git
    # checkout, which moves by git (Syncthing copies .git while both machines write to it and leaves conflict
    # files inside, which corrupts the repository), and a reference repo is someone else's, cloned again
    # from GitHub when needed. Vantage names them branches-<part>, hence the third pattern; the reference
    # folders are referanced-repo or referanced-repos. (?d): Syncthing may delete those ignored files when
    # their folder is deleted on another machine.
    projects = {
      path = "${home}/Storage/Projects";
      ignore = [ "/**/.git" "/*/branches" "/*/branches-*" "(?d)/*/referanced-repo*" "(?d)/*/referenced-repo*" ];
    };
  };

  # The rsync pairs and borg backups it runs (matrix/home/sync-backup-manager); every machine's
  # `matrix sync config` shows them.
  #   interval      a systemd time span ("1h"), or "inotify:<fallback>" to copy as soon as files change.
  #   source/target { path } is here, { host; path; } is another machine over SSH (host = a machine's
  #                 name, hosts/<name>), one this machine may reach.
  #   move          true = remove from source after copying; "15d" = only files older than 15 days.
  #   deleteTarget  true = mirror deletions; a number = mirror them only while fewer than that many would go.
  #   requireMount  refuse to run unless this path is a mounted drive (never fill the root disk instead).
  #   silent        do not log successful runs.
  #   ignore        what not to copy, written as Syncthing's ignore ("/**/.git", "/*/branches"); not with a
  #                 move after some days.
  # A backup (matrix.machine.sync.backups) archives `source` into the borg `repository` every `interval`, and
  # prunes old archives to `keep` (requireMount as above; loopTree: one archive per entry directly under
  # source).
  # The music library is not a pair: Syncthing keeps it (musicLibrary, on the local-storage drive) and the
  # phone's SD Music the same (the folder music above).
  matrix.machine.sync.pairs = [
    {
      name = "nebuchadnezzar-logs-to-local-storage";
      source = { host = "nebuchadnezzar"; path = "${homeOf "nebuchadnezzar"}/.local/share/matrix"; };
      target = { path = "/mnt/local-storage/Logs"; };
      requireMount = "/mnt/local-storage";
      interval = "30min";
      silent = true;
    }
    {
      name = "mjolnir-logs-to-storage";
      source = { path = "${home}/.local/share/matrix"; };
      target = { path = "/mnt/local-storage/Logs"; };
      requireMount = "/mnt/local-storage";
      interval = "30min";
      silent = true;
    }
    {
      name = "logos-call-recordings-to-mjolnir";
      source = { host = "logos"; path = "/storage/emulated/0/Recordings/Call recordings"; };
      target = { path = "${home}/Storage/Voice/Sound/Call recordings"; };
      interval = "1h";
      move = "20d";
    }
    {
      name = "logos-sd-camera-to-mjolnir";
      source = { host = "logos"; path = "${private.cardRoot}/DCIM/Camera"; };
      target = { path = "${home}/Storage/Pictures/Camera"; };
      interval = "1h";
      move = "10d";
    }
    {
      name = "logos-dcim-camera-to-mjolnir";
      source = { host = "logos"; path = "/storage/emulated/0/DCIM/Camera"; };
      target = { path = "${home}/Storage/Pictures/Camera"; };
      interval = "1h";
      move = "10d";
    }
    {
      name = "logos-pictures-to-mjolnir";
      source = { host = "logos"; path = "/storage/emulated/0/Pictures"; };
      target = { path = "${home}/Storage/Pictures"; };
      interval = "1h";
      move = "10d";
    }
    # A mirror, deletions included, but capped at 500: an SD card that failed to mount looks like
    # 'every file was deleted'.
    {
      name = "logos-sd-backup-to-mjolnir";
      source = { host = "logos"; path = "${private.cardRoot}/Backup"; };
      target = { path = "${home}/Storage/Data/AppData/logos/Backups"; };
      interval = "1d";
      deleteTarget = 500;
    }
    {
      name = "logos-sd-pictures-to-mjolnir";
      source = { host = "logos"; path = "${private.cardRoot}/Pictures"; };
      target = { path = "${home}/Storage/Pictures"; };
      interval = "1d";
      move = "10d";
    }
    # Full storage sync. Not Voice/Music: the music library lives on this drive itself (musicLibrary), and left
    # out it is neither copied over nor deleted there.
    {
      name = "mjolnir-storage-to-local-storage";
      source = { path = "${home}/Storage"; };
      target = { path = "/mnt/local-storage/Storage"; };
      requireMount = "/mnt/local-storage";
      ignore = [ "/Voice/Music" ];
      interval = "1d";
      deleteTarget = 500;
    }
    {
      name = "mjolnir-projects-to-mega";
      source = { path = "${home}/Storage/Projects"; };
      target = { path = "/mnt/cloud-mega/Projects"; };
      requireMount = "/mnt/cloud-mega";
      ignore = [ "/**/.git" "/*/branches" "/*/branches-*" "/*/referanced-repo*" "/*/referenced-repo*" ];
      interval = "1d";
      deleteTarget = 500;
    }
    {
      name = "mjolnir-data-to-mega";
      source = { path = "${home}/Storage/Data"; };
      target = { path = "/mnt/cloud-mega/Data"; };
      requireMount = "/mnt/cloud-mega";
      interval = "1d";
      deleteTarget = 500;
    }
    {
      name = "mjolnir-programs-to-mega";
      source = { path = "${home}/Storage/Programs"; };
      target = { path = "/mnt/cloud-mega/Programs"; };
      requireMount = "/mnt/cloud-mega";
      interval = "1d";
      deleteTarget = 500;
    }
  ];

  # Its named logs (matrix/system/matrix): `matrix log <name>` reads the file at path on this machine, from every
  # machine. loggerTargets: matrix-logger copies the journal lines selector picks (journalctl -t/-p/-u) into
  # path, readable as `matrix log <name>` too. Paths are written out in full on purpose: each file lives at
  # exactly this path here.
  matrix.machine.logs = {
    logPaths = [
      { name = "sync-backup"; path = "${home}/.local/share/matrix/mjolnir-sync_backup_logs.json"; }
      { name = "network-device-logs"; path = "${home}/.local/share/matrix/mjolnir-network_device_log.json"; }
      { name = "network-device-list"; path = "${home}/.local/share/matrix/mjolnir-network_devices.json"; }
      { name = "network-device-names"; path = "${home}/.local/share/matrix/mjolnir-network_device_names.json"; }
      { name = "file-changes"; path = "${home}/.local/state/fct.json"; }
      { name = "music"; path = "${home}/.local/share/matrix/mjolnir-storage_logs.json"; }
      { name = "git-sync"; path = "${home}/.local/share/matrix/mjolnir-git_sync.json"; }
      { name = "file-watch"; path = "${home}/.local/share/matrix/mjolnir-file_watch.json"; }
    ];
    loggerTargets = [
      {
        name = "syncthing";
        selector = "-t matrix-syncthing";
        path = "${home}/.local/share/matrix/mjolnir-syncthing.json";
      }
      {
        name = "login";
        selector = "-t sshd -t sshd-session -t sshd-auth -t sudo -t su -t systemd-logind";
        path = "${home}/.local/share/matrix/mjolnir-login.json";
      }
      {
        name = "system";
        selector = "-p err..emerg";
        path = "${home}/.local/share/matrix/mjolnir-system.json";
      }
      {
        name = "build";
        selector = "-t matrix-security-manager-build";
        path = "${home}/.local/share/matrix/mjolnir-build.json";
      }
      {
        name = "boot";
        selector = "-t matrix-security-manager-boot";
        path = "${home}/.local/share/matrix/mjolnir-boot.json";
      }
      {
        name = "password";
        selector = "-t matrix-security-manager-password";
        path = "${home}/.local/share/matrix/mjolnir-password.json";
      }
    ];
  };

  # ── Every machine ───────────────────────────────────────────────────────
  # What all the machines have; hosts/TEMPLATE.nix starts a new one with it.

  # The main user: its name and password from the vault (matrix-login-mjolnir),
  # its full name from its vault note matrix-host-mjolnir. A plain password lands in
  # /nix/store as it is, where every program on the machine can read it: fine
  # on a machine only you use (osiris, on the open internet, takes a hash
  # instead).
  users.users.${user} = {
    isNormalUser = true;
    description = me.fullName or "";
    # networkmanager: change Wi-Fi. wheel: may use sudo. adbusers: may talk
    # to Android phones over USB (below).
    extraGroups = [ "networkmanager" "wheel" "adbusers" ];
    shell = pkgs.zsh;
    # Its services run without a login: user services start at boot and
    # survive logout, like system services.
    linger = true;
    password = vault."matrix-login-mjolnir".password;
    # Fixed, because the backup drive's owner is a number in its mount
    # options (see drive-owner below). This is what `id -u` shows today.
    uid = 1001;
  };
  programs.zsh.enable = true;   # the user's shell, enabled system-wide too

  # Android phones over USB: systemd's 70-uaccess.rules marks every adb and
  # fastboot device (ID_DEBUG_APPLIANCE) but gives it only to whoever sits
  # at the screen, so over SSH adb gets "Access denied". The adbusers group
  # (gone from NixOS with programs.adb) may open them too, from any login.
  users.groups.adbusers = { };
  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ENV{ID_DEBUG_APPLIANCE}=="android", MODE="0660", GROUP="adbusers"
  '';

  # Time, language, keyboard: menus and messages in English; dates, numbers,
  # money and paper sizes the Turkish way (every LC_* but the language).
  time.timeZone = "Europe/Istanbul";
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = lib.genAttrs [
    "LC_ADDRESS" "LC_IDENTIFICATION" "LC_MEASUREMENT" "LC_MONETARY" "LC_NAME"
    "LC_NUMERIC" "LC_PAPER" "LC_TELEPHONE" "LC_TIME"
  ] (_: "tr_TR.UTF-8");
  console.keyMap = "trq";

  # Boot: systemd-boot, on UEFI.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  # Nix and packages.
  nix.package = pkgs.nix;
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nixpkgs.config.allowUnfree = true;   # Nvidia, Discord, Steam, …
  # Small tools for root and every user; everything else belongs in a
  # home-manager profile. moreutils is here for `sponge`, which the
  # fingerprint (gxfp) setup steps use to write the vault in place.
  environment.systemPackages = with pkgs; [ git vim neovim unzip curl wget htop moreutils ];
  # Lets downloaded, non-Nix programs run (Mason's language servers in nvim,
  # prebuilt SDK tools). These two libraries are what they need.
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [ stdenv.cc.cc.lib zlib ];
  programs.ssh.startAgent = true;   # one SSH agent per login, so a key is typed once per session

  # Network: random MAC addresses on Wi-Fi and cable, so networks cannot
  # track this machine across visits.
  networking.networkmanager = {
    enable = true;
    wifi.macAddress = "random";
    ethernet.macAddress = "random";
  };
  # The ports the user's home-manager apps ask for (Syncthing when opened,
  # …, modules/home-manager/firewall.nix): a home-manager module cannot open
  # the firewall itself.
  networking.firewall = {
    inherit (config.home-manager.users.${user}.networking.firewall)
      allowedTCPPorts allowedUDPPorts allowedTCPPortRanges allowedUDPPortRanges;
  };

  # Home-manager runs for the main user; its apps, services and profiles are
  # in home-manager.users.${user} at the end.
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    backupFileExtension = "backup-$(date +%Y%m%d)";
    extraSpecialArgs = { inherit inputs system pkgs-unstable hostName; };
  };

  # ── Settings of the system modules above ───────────────────────────────
  hardware.zram.memoryPercent = 100;

  programs.earlyoom = {
    preferPattern = "(^|/)(java|node)$";
    avoidPattern = "(^|/)(sshd|tailscaled|systemd|dbus-broker|dockerd|containerd|containerd-shim.*|postgres|mysqld|mariadbd|tmux|nix-daemon)$";
    enableNotifications = false;   # no desktop here to show them
  };

  # On Docker's bridge address, so the Discord bridge's container reaches
  # it; not opened to any other machine.
  services.dpi-proxy.listen = "172.17.0.1";

  # Matrix grants the main user its own switch and cleanup commands.
  # No additional command sets from the vault on this server.
  services.sudo.rules = [ ];
  services.sudo.user = user;

  services.matrix.securityUpdates.enable = true;
  services.matrix.logger = {
    enable = true;             # copy chosen journal logs into files
    directory = "${home}/.local/share/matrix";
  };

  # Log lines sent into Matrix rooms, for log-reporter (off: its import is
  # commented out above). Uncomment both to bring it back.
  # services.log-reporter.sources = [
  #   {
  #     name = "sync";
  #     path = "${home}/.local/share/matrix/mjolnir-sync_backup_logs.json";
  #     match = {
  #       status = [ "fail" "warn" ];
  #     };
  #     fields = [ "name" "source" "target" "size" "log" ];
  #   }
  #   {
  #     name = "sync";
  #     path = "${home}/.local/share/matrix/mjolnir-syncthing.json";
  #     match = {
  #       status = [ "fail" "warn" ];
  #     };
  #     fields = [ "name" "source" ];
  #   }
  #   { name = "system"; path = "${home}/.local/share/matrix/mjolnir-boot.json"; style = "power"; }
  #   { name = "network-security"; path = "${home}/.local/share/matrix/mjolnir-login.json"; style = "ssh"; }
  #   {
  #     name = "network-security";
  #     path = "${home}/.local/share/matrix/mjolnir-network_device_log.json";
  #     match = {
  #       status = [ "fail" "warn" ];
  #     };
  #     fields = [ "data" ];
  #   }
  # ];

  services.fct-watch.extraIgnore = [ "~/Storage/Data/AppData" ];   # Docker containers' own data

  # The home network, scanned every minute (5 by default): a device new there
  # notifies in the "Matrix" room within a minute of joining.
  services.security-manager.networkScanInterval = "1min";

  # The backup drive is exFAT: it stores no owners, so the owner goes into
  # its mount options. It was uid 1000 (the laptop's user), so nothing
  # running as the user here could write a backup to it.
  services.drive-owner.drives = [ "/mnt/local-storage" ];

  # The same USB disk sometimes stays mounted while every read fails with
  # "Input/output error". Syncs and backups then remount it (up to three
  # times) through this root helper, and USB disks are kept from power
  # saving, which is what drops the link. `matrix sync drives` checks it.
  services.drive-recover.drives = [ "/mnt/local-storage" ];

  # Mounted only while something uses it: a sync or backup mounts it, keeps
  # it until it ends, and it is unmounted after 2 minutes idle. A USB drop
  # between runs then finds nothing mounted, and the exFAT stays clean. The
  # first mount after it is plugged in waits for its file system check
  # (about 3 minutes); later ones take a second.
  services.drive-automount.drives = [ "/mnt/local-storage" ];

  # Whose sound snapcast streams: the main user, put in the audio group.
  services.snapcast.user = user;
  # The tailnet only: it listens on this machine's tailnet address.
  services.snapcast.ip = net.self.ip;

  # ── Settings of the server apps above ──────────────────────────────────
  # Every app's folders belong to the main user, and its services run as it.
  services.assistant.user = user;    # the reminders too
  services.karakeep.user = user;     # its RSS feeds too
  services.metabase.user = user;
  services.nextcloud.user = user;
  services.ntfy.user = user;
  services.oracle.user = user;
  services.rsshub.user = user;
  services.stemdeck.user = user;
  services.synapse.user = user;      # every bridge too
  services.serverApps.user = user;   # ~/Storage/Data/AppData/server, where they all keep their data
  services.openshell.user = user;
  # The shell can start before the first project sync. Leave existing permissions alone.
  systemd.tmpfiles.rules = [ "d ${home}/${projectsSubdir} :0700 :${user} :users -" ];
  services.openshell.shells = [
    (import ../../matrix/helpers/project-manager-shell.nix {
      inherit pkgs;
      projects = "~/${projectsSubdir}";
      mailSocketDir = managerSocketDir "matrix-synapse-mail";
      tasksSocketDir = managerSocketDir "matrix-nextcloud-tasks";
    })
  ];
  systemd.services.matrix-openshell-shell-project-manager = {
    after = map (name: "${name}.socket") managerSockets;
    requires = map (name: "${name}.socket") managerSockets;
  };
  services.planner = {
    linkRooms = config.services.synapse.karakeepLinks.rooms;
    projectsFolder = "Projects";
    calendar = "Main";
    personalList = "Main";
    projectList = "Project";
  };
  services.vaultwarden.bitwardenSync.user = user;
  # Where they listen and are reached: this machine's Tailscale address (its vault note).
  services.karakeep.address = me.ip;
  services.nextcloud.address = me.ip;
  services.synapse.address = me.ip;   # Synapse and the bridges reach each other there
  services.openshell.address = me.ip;
  services.t3code.address = me.ip;
  services.t3code.projectHosts = [ "mjolnir" "nebuchadnezzar" ];
  services.t3code.skillPool = ../../matrix/skills;
  services.agentTools.address = me.ip;
  # Its MagicDNS name (<name>.<tailnet>), where `tailscale serve` answers them over HTTPS.
  services.openshell.dnsName = net.self.dns;
  services.vaultwarden.dnsName = net.self.dns;
  services.synapse.dnsName = net.self.dns;
  services.synapse.bridges.matrix.matrixPackage = config.services.matrix.package;   # the `matrix` command whose logs it posts
  services.ntfy.baseUrl = "https://${net.self.dns}:${toString config.services.ntfy.tailscaleServePort}";   # where the phone reaches ntfy
  # `matrix vault create-key t3`: OpenShell's key maker, given to the vault's command.
  programs.nx-vault.keyMakers.t3 = config.programs.openshell.keyMaker;

  # NixOS's own Ollama service (modules/server/ollama sets it up).
  # services.ollama = {
  #   package = pkgs.ollama-cuda;  # runs on the NVIDIA card
  #   loadModels = [ "qwen3:4b" "qwen2.5-coder:3b" ];
  # };

  # The agent behind the assistant room and the voice service (it came with
  # them): Claude Haiku 5.5 thinking at xhigh, through CLIProxyAPI, with every
  # agent tool. When the subscription's limit is used up it says "limit
  # reached" and when it resets, instead of waiting. Before 2026-11-23 this was
  # AnythingLLM's @agent on OpenRouter (Xiaomi MiMo-V2.6-Flash).
  services.agent = {
    model = "claude-haiku-5-5(xhigh)";
    # {datetime} becomes the time of each message.
    prompt = ''
      You are the user's home assistant. Now is {datetime}, Europe/Istanbul
      time. Answer in the user's language, briefly, for reading on a phone.

      Use the tools to find things out and to do things; never say
      something is done unless a tool's answer says so, and pass on the
      link it gives. Make tool calls through the tool interface, never as
      text. Send, email, close or delete only when the user asked for
      exactly that.

      Messages: every chat is a Matrix room -- WhatsApp, Signal, Discord,
      SMS (kind=sms), email (kind=mail). "Unread messages",
      "any SMS?", "new emails?": chat_messages without a room (kind=sms or
      kind=mail to narrow). A person's chat: chat_messages room=<name>. A
      long message or an email in full: chat_messages message=<its m:id>.
      Old messages: chat_messages search=<words>. Answering a message:
      chat_send reply_to=<m:id>. An SMS: chat_send to that person's SMS
      room (kind=sms). Emails: email_send (a new one: to, subject, body; an
      answer: reply_to=<the email's m:id>). Photos, documents and voice
      messages in chats: chat_file (op=read, or op=save into Nextcloud).
      Marking read: chat_mark_read, only when asked. A note that the user
      sent a photo, file or voice message means: read it with chat_file
      first, then answer.

      Calendar: anything the user says is on a day -- an appointment,
      exam, meeting, class, program, trip, payment, "there is X on
      Friday" -- is added with calendar op=add to the Reminders calendar
      unless they name another, without asking first. A reminder at a
      time is remind= on that same event (e.g. 1h, 1d, or a time), not a
      second event. Every event in Reminders is also messaged to the user
      at 21:00 the evening before.

      Tasks: "add a task", or anything the user has to do: tasks op=add to
      the Main list unless they name another. Make the title short and
      clear (fix typos, keep their language), put details in notes, and
      set the one tag in use that fits it best.

      GitHub: the user names the repository (a name like Nixup is
      enough); when they did not, ask which one -- never pick one
      yourself. github_issues for issues: op=latest, op=unread,
      op=off_board (not on the roadmap board yet), op=show, op=create (to
      the board: column Bugs for a bug, Features for a feature when they
      say none; progress Waiting unless they say otherwise), op=change for
      column, progress or status. Boards (roadmaps) and their columns:
      github_issues op=board_create, op=columns, op=board_delete -- a
      board's columns are its Status options, never new fields. github_cli
      for everything else on GitHub (pull requests, releases, runs); when
      it answers an error, nothing was done.

      Music: "install/download <song>": music op=install
      query="<artist> - <song>" (it picks the closest match, Deezer first,
      YouTube when Deezer has nothing close). A Deezer or YouTube link
      (track, album, playlist): music op=install query=<the link>.
    '';
  };

  services.nextcloud = {
    port = 8001;
    dataPath = serverData "nextcloud";
    domains = [ net.self.dns ];
    # Passwords come from the vault (server.users.<name>).
    users = {
      ${private.accounts.primary} = {
        password = private.primary.password;
        isAdmin = true;
        storageRoot = "${home}/Storage";
        # Data holds every app's live databases; keep them out of Files.
        storageExclude = [ "Data" ];
      };
      ${private.accounts.secondary} = {
        storageRoot = private.services.secondaryRoot;
        password = private.secondary.password;
      };
    };
    agentTools.account = private.accounts.primary;
    agentTools.shellTasksUser = user;
  };

  services.karakeep = {
    port = 8003;
    dataPath = serverData "karakeep";
    rss = {
      intervalSeconds = 300;
      lists = private.services.lists;
      # Once: also tag what the old per-feed lists hold. Safe to leave on.
      migrateLists = true;
      feedGroups = private.services.feedGroups;
    };
  };

  services.rsshub.port = 8007;
  # Instagram answers RSSHub's /instagram/... routes with 401 unless it is
  # logged in: the cookie of a logged-in browser session (the whole Cookie
  # header) goes in the vault as the item matrix-rsshub-settings, field instagramCookie. Without it those
  # feeds stay empty and karakeep-rss says so.
  services.rsshub.environment = lib.optionalAttrs ((vault."matrix-rsshub-settings".instagramCookie or "") != "") {
    IG_COOKIE = vault."matrix-rsshub-settings".instagramCookie;
  };

  services.metabase = {
    port = 8004;
    dataPath = serverData "metabase";
  };

  services.cliproxyapi.settings.server.port = 8017;

  services.stemdeck = {
    port = 8011;
    dataPath = serverData "stemdeck";
    cachePath = serverData "stemdeck-cache";
    tailscaleServe = true;
  };

  services.assistant.rooms = private.services.assistantRooms;
  services.assistant.reminders.calendars = private.services.calendars;

  # Scheduled AI reports (oracle): each task runs `command`, asks the model
  # `prompt` about its output, and posts the answer into `room`. When:
  # onCalendar (a time, e.g. "*-*-* 07:00:00") or interval (e.g. "1d"). keep:
  # which end of long output to keep (head/tail). packages: extra programs
  # the command needs. enable = false keeps a task written down but off.
  services.oracle.tasks = [
    {
      name = "errors";
      title = "Yesterday's errors";
      room = "oracle: reports";
      onCalendar = "*-*-* 08:00:00";
      keep = "head";
      command = ''
        journalctl --since yesterday --until today -p err --no-pager -o short-iso \
          | sed -E 's/^[^ ]+ [^ ]+ //; s/[0-9]{4,}/N/g' \
          | sort | uniq -c | sort -rn | head -80
      '';
      prompt = ''
        These are yesterday's error lines from one machine, each
        prefixed by how many times it occurred.

        Say which problems actually matter, most serious first, and
        what each one appears to be. Group things that are the same
        problem wearing different words. Ignore anything that is
        routine noise rather than a fault.

        Be brief. If nothing here is worth acting on, say so in one
        line instead of writing a report.
      '';
    }
    # Off: the most expensive report (about ten minutes of CPU on a month of chat). Set enable to true
    # to run it on the 1st of each month at 09:00, or run it once with: systemctl start
    # matrix-server-oracle-people
    {
      name = "people";
      enable = true;
      title = "Kimin nesi var";
      room = "oracle: person analyze";
      onCalendar = "*-*-01 09:00:00";
      keep = "tail";
      maxInputChars = 100000;
      command = ''
        jq -r --argjson cutoff "$(date -d '1 month ago' +%s)" '
          select((.epoch|tonumber) >= $cutoff)
          | select(.bridge != "sms" and .bridge != "mail")
          | select(.room != "WhatsApp Status Broadcast")
          | select((.message // "") | length > 0)
          | "\(.datetime[5:16]) [\(.room)] \(.sender_name // "?"): \(.message)"
        ' ${home}/.local/share/matrix/mjolnir-chat.json
      '';
      prompt = ''
        Aşağıda son bir ayın sohbet kayıtları var. Her satır şu
        biçimde: tarih [oda] kişi: mesaj. Mesajlar çoğunlukla Türkçe.

        Kişi kişi yaz. Her kişi için:
        - Genel ruh hâli nasıl görünüyor (neşeli, yorgun, gergin,
          kapalı, canı sıkkın)
        - Bunu hangi mesajından anladın: kısa bir alıntı ver
        - Sana karşı tavrı iyi mi, kötü mü, nötr mü

        Sadece yeterince mesajı olan kişileri yaz. Üç beş mesajdan
        ruh hâli çıkarma, o kişiyi atla.

        Sonunda iki satır: kimin durumu iyi görünmüyor ve neden.

        Tahmin yürütme. Emin olamadığın yerde "belirsiz" de. Kısa tut,
        kişi başı üç dört satırı geçme.
      '';
    }
    {
      name = "calendar";
      title = "Yarın ve kaçanlar";
      room = "oracle: plans";
      onCalendar = "*-*-* 07:00:00";
      keep = "head";
      packages = [ pkgs.todoman ];
      command = ''
        echo "BUGÜN: $(date '+%Y-%m-%d %A')"
        echo
        todo list --sort due
      '';
      prompt = ''
        Aşağıda yapılacaklar listem var. Satırlar şöyle görünür:
        [ ] numara  ne zaman  başlık @liste
        "today" bugün, "tomorrow" yarın, "in 7 days" yedi gün sonra,
        "2 days ago" iki gün gecikmiş demektir. ⟳ işareti tekrar eden
        iştir. Listede sadece bitmemiş işler var.

        Şunları madde madde yaz:
        1. GECİKENLER: tarihi geçmiş olanlar ("... ago"). Kaç gün
           geciktiğini yaz. Yoksa "yok" de.
        2. BUGÜN: "today" olanlar. Yoksa "yok" de.
        3. YARIN: "tomorrow" olanlar. Yoksa "yok" de.
        4. BU HAFTA: yedi gün içinde olanlar, en yakın önce.

        Tarihi olmayanları ("no due date") hiç yazma.

        Başlıkları listede yazdığı gibi ver, kendin iş uydurma.
        Kısa tut, yorum ekleme.
      '';
    }
  ];

  services.agentTools.github.owners = private.services.githubOwners;

  # The assistant's music tool asks the music room's bot (below), which
  # runs `sm` here.
  services.synapse.agentTools.musicBot = private.accounts.musicBot;
  services.synapse.agentTools.shellMailUser = user;

  services.ntfy = {
    port = 8009;
    dataPath = serverData "ntfy";
    tailscaleServe = true;       # HTTPS on 8443 (Android refuses plain HTTP)
  };

  # services.netdata.dataPath = serverData "netdata";

  services.vaultwarden = {
    tailscaleServe = true;
    # The vault came from osiris (closed): copied into this folder, it is
    # moved in at the first start here and the folder renamed
    # vaultwarden-import.imported-<time> (delete that once all looks right).
    # Does nothing once a vault is here.
    importFrom = "${home}/vaultwarden-import";
  };

  services.synapse = {
    port = 8008;
    dataPath = serverData "synapse";
    # Permanent: the domain in every user ID (@name:<this>).
    serverName = net.self.dns;
    # HTTPS on 443 through Tailscale, which browser clients require.
    tailscaleServe = true;
    publicBaseUrl = "https://${net.self.dns}";

    # Accounts made for bots that run elsewhere.
    extraUsers = [
      { login = private.accounts.musicBot; password = vault."matrix-music".password; }
    ];

    # Lets the room-analyzer bot into every SMS room the bridge makes.
    bridges.sms.observers = [ (private.accounts.smsObserver + ":" + net.self.dns) ];

    # The GitHub watcher: every repository below is its own Matrix user in the
    # room "GitHub". Switches: releases, tags, commits (true for the default
    # branch, or a branch name), issues, pulls, merges, comments, reviews,
    # stars; one left out comes from `defaults`. Everything watched is public.
    bridges.github = {
      owners = [ admin ];
      # Only repositories already on the watch list, under our GitHub accounts.
      issueCommentOwners = if private.services.githubOwners == [ ]
        then [ private.github.user ] else private.services.githubOwners;
      defaults = {
        releases = true;
        tags = false;
        commits = false;
        issues = false;
        pulls = false;
      };
      inherit (private.services) repos follow;
    };

    bridges.postmoogle = {
      relay = true;
      relayFrom = mailboxes.${private.accounts.relay}.smtp;
      openFirewall = false;      # only mail-fetch on this machine talks to it
      fetch = {
        # New mail is pushed by the server (IMAP IDLE, the default), so it
        # shows up within seconds without polling.
        accounts = mailboxes;
        # Every mail also saved as a mail file (backed up with Documents).
        archive = "${home}/Storage/Documents/Mail";
        # Each night: junk to Trash, once it is in Matrix and in the archive
        # and older than its rule's keepDays (Trash empties itself after 30
        # days). from / subject: regular expressions, any case; one or both
        # (both must match). First matching rule wins. accounts (optional):
        # the mailboxes it is for; left out, every one.
        cleanup = {
          enable = true;
          rules = [
            {
              name = "verification codes";
              subject = "(verification|confirmation|security|login|log-in|sign[- ]?in|one[- ]time|access|authentication|2fa|two[- ]factor)\\s+(pass)?code|\\botp\\b|\\bcode is\\b|is your\\b.{0,40}\\bcode\\b|doğrulama kodu|onay kodu|güvenlik kodu|giriş kodu|tek kullanımlık|sıfırlama kodu";
              keepDays = 1;
            }
            {
              name = "sign-in alerts";
              subject = "new sign[- ]?in|new login|new device|security alert|sign[- ]?in attempt|login attempt|yeni oturum|yeni giriş|güvenlik uyarısı|hesabınıza giriş";
              keepDays = 7;
            }
            { name = "delivery notices"; from = "mailer-daemon@|postmaster@"; keepDays = 7; }
          ];
        };
      };
    };

    logPath = "${home}/.local/share/matrix/mjolnir-chat.json";
    logMediaPath = "${home}/Storage/Pictures/Unconfigured/synapse";
    logSources = [ "whatsapp" "signal" "mail" "sms" ];

    # Once: also tag what the old per-room lists hold. Safe to leave on.
    karakeepLinks.migrateLists = true;
    # The rooms whose links and files go into Karakeep, by room id.
    karakeepLinks.rooms = map (id: id + ":" + net.self.dns) private.services.roomIds;

    roomAnalyzer.model = "matrix";
    # A prompt per room. match: a room name, alias or id (exact), or with
    # prefix = true the start of the name, or with contains = true any part
    # of it. First matching rule wins. Optional: model, endpoint, apiKey,
    # skipWhen, replaceOriginal; enable = false keeps a rule written down but off.
    roomAnalyzer.rooms = [
      # Every SMS room ('SMS: <number>'): replied with the verification code in the message. Switched
      # off; set enable to true to bring it back.
      {
        match = "SMS: ";
        prefix = true;
        enable = false;
        prompt = ''
          You extract verification codes from SMS messages.

          If the message contains a 5-6 digit verification code,
          reply with that code and nothing else -- no label, no
          punctuation, no explanation.

          If it does not, do nothing.
        '';
      }
      # Invite the room analyzer to each mailbox room once.
      {
        match = "disroot.org";
        contains = true;
        prompt = ''
          Read the email.
          if email is a verification email that sends code or link, return just that code or link.
          else write the topic of the email in ONE simple sentence with replying.
          Use easy, basic words. No jargon.
          Do not explain anything else. Only output the one sentence.
        '';
      }
      {
        match = "gmail.com";
        contains = true;
        prompt = ''
          Read the email.
          if email is a verification email that sends code or link, return just that code or link.
          else write the topic of the email in ONE simple sentence with replying.
          Use easy, basic words. No jargon.
          Do not explain anything else. Only output the one sentence.
        '';
      }
    ];
  };

  # ── Secrets, from the vault ─────────────────────────────────────────────
  # Every secret this machine's modules take, set straight from the vault:
  # nx-vault fetches it before every build. vault."<item>/<user>" is one of
  # several items with one name. The user's own (ssh, git, Syncthing, …) are
  # in home-manager.users below.

  # This machine: how it joins the tailnet, and the main SSH key pair.
  programs.tailscale.authKey = vault."matrix-key-tailscale".key;
  services.ssh.privateKey = vault."matrix-ssh-main".key;
  services.ssh.publicKey = vault."matrix-ssh-main".pub;
  # The Mega disk, /mnt/cloud-mega (megaDisk and cloud above), its files the main user's.
  services.cloud-mounts = { sections = cloud.remotes; disks = cloud.disks; inherit user; };

  # Synapse, its database, and the home server's admin account (admin, above).
  services.synapse.registrationSharedSecret = vault."matrix-key-synapse_registration".key;
  services.synapse.macaroonSecretKey = vault."matrix-key-synapse_macaroon".key;
  services.synapse.formSecret = vault."matrix-key-synapse_form".key;
  services.synapse.database.user = vault."matrix-postgres-synapse".user;
  services.synapse.database.password = vault."matrix-postgres-synapse".password;
  services.synapse.database.name = vault."matrix-postgres-synapse".db;
  services.synapse.admin.username = admin;
  services.synapse.admin.password = vault."matrix-server-admin".password;
  # The bots' Matrix passwords.
  services.synapse.bridges.postmoogle.password = vault."matrix-postmoogle".password;
  services.synapse.bridges.postmoogle.dataSecret = vault."matrix-key-postmoogle_data".key;
  services.synapse.roomAnalyzer.password = vault."matrix-room-analyzer".password;
  services.oracle.password = vault."matrix-oracle".password;
  services.synapse.bridges.matrix.password = vault."matrix-bridge".password;
  services.synapse.bridges.github.password = vault."matrix-github".password;
  services.synapse.bridges.artificialAnalysis.password = vault."matrix-aimodels".password;
  # The bridges' own keys: GitHub and GitLab, Artificial Analysis, and the appservices.
  services.synapse.bridges.github.token = private.github.key;
  services.synapse.bridges.github.gitlab.token = vault."gitlab.com".key;
  services.synapse.bridges.github.gitlab.host = vault."gitlab.com".host;
  services.synapse.bridges.artificialAnalysis.apiKey = vault."artificialanalysis.ai".key;
  services.synapse.bridges.sms.appservice = {
    id = vault."matrix-key-appservice_sms_kdeconnect".id;
    asToken = vault."matrix-key-appservice_sms_kdeconnect".key;
    hsToken = vault."matrix-key-appservice_sms_kdeconnect".hsToken;
  };

  # Nextcloud database, administrator and calendar access.
  services.nextcloud.database.user = vault."matrix-postgres-nextcloud".user;
  services.nextcloud.database.password = vault."matrix-postgres-nextcloud".password;
  services.nextcloud.database.name = vault."matrix-postgres-nextcloud".db;
  services.nextcloud.admin.username = admin;
  services.nextcloud.admin.password = vault."matrix-server-admin".password;
  services.nextcloud.agentTools.username = private.primary.user;
  services.nextcloud.agentTools.password = private.primary.password;
  services.assistant.password = vault."matrix-nextcloud-agent".password;

  # The agent tools' GitHub, Karakeep, CLIProxyAPI, Vaultwarden. (AnythingLLM's,
  # off since 2026-11-23: services.anythingllm.jwtSecret/sigKey/sigSalt/apiKey/
  # openrouterApiKey = vault."matrix-key-anythingllm_jwt"/"matrix-key-anythingllm_sig_key"/
  # "matrix-key-anythingllm_sig_salt"/"matrix-key-anythingllm_api"/"openrouter.ai".key.)
  services.agentTools.github.token = private.github.key;
  services.karakeep.nextauthSecret = vault."matrix-key-karakeep_nextauth".key;
  services.karakeep.meiliMasterKey = vault."matrix-key-karakeep_meili".key;
  services.karakeep.apiKey = vault."matrix-key-karakeep_api".key;
  services.cliproxyapi.apiKey = vault."matrix-key-cliproxyapi".password;   # what CLIProxyAPI's clients send
  services.cliproxyapi.managementKey = vault."matrix-key-cliproxyapi_management".password;   # its web panel's password (:8017/management.html)
  services.vaultwarden.adminToken = vault."matrix-vaultwarden-admin".hash;
  services.vaultwarden.publicDomain = vault."matrix-vaultwarden-admin".domain;

  # ── The user (home-manager) ─────────────────────────────────────────────
  home-manager.users.${user} = {
    imports = [
      ../../modules/home-manager/firewall.nix                # the ports its apps ask for (opened above)

      # Services
      ../../matrix/home/git-sync           # keeps the repos below cloned and pulled
      ../../matrix/home/project-manager    # the `pm` command
      ../../matrix/home/storage-manager    # `sm`: the music library (below)
      ../../matrix/home/sync-backup-manager   # pairs and backups: matrix.machine.sync above
      ../../matrix/home/syncthing          # folders: matrix.machine.syncthing above
      ../../modules/home-manager/services/tmux-activity
      ../../modules/home-manager/services/tmux-branch-open
      ../../matrix/home/vdirsyncer-sync

      # Package sets. cli-android and cli-fdroid: pmc builds APKs here, and
      # publishes them (fdroid, apksigner, gh, sshpass), like on the laptop.
      ../../profiles/home/cli-android.nix
      ../../profiles/home/cli-base.nix
      ../../profiles/home/cli-fdroid.nix

      # Apps
      ../../modules/home-manager/apps/git
      ../../modules/home-manager/apps/glab           # GitLab command line (token in the vault)
      ../../matrix/home/zsh
      ../../matrix/home/ssh
      ../../modules/home-manager/apps/tmux           # (also saves the sessions at shutdown)
      ../../modules/home-manager/apps/nvim
      ../../matrix/home/fct
      ../../modules/home-manager/apps/python
      ../../modules/home-manager/apps/vdirsyncer
      ../../modules/home-manager/apps/khal
      ../../modules/home-manager/apps/todoman
      ../../modules/home-manager/apps/rclone         # rclone.conf, which the /mnt/cloud-<name> mounts read
      ../../modules/home-manager/apps/codex          # Codex, through this machine's CLIProxyAPI
    ];

    home.username = user;
    home.homeDirectory = home;
    home.stateVersion = "25.05";
    programs.home-manager.enable = true;   # the `home-manager` command

    programs.git.settings.user = private.gitUser;

    # Codex asks this machine's own CLIProxyAPI.
    programs.codex.cliproxyapi.url = "http://127.0.0.1:${toString config.services.cliproxyapi.settings.server.port}/v1";

    # Kept cloned and pulled, every 30 minutes: this flake's own repository.
    services.git-sync.repos = [
      {
        name = "Matrix";
        url = "https://github.com/by-architect/Matrix";
        branch = "main";
        fastForwardOnly = true;
        path = "${home}/Matrix";
        interval = "30min";
      }
    ];

    # Host keys accepted by hand on any machine: in the vault (the item
    # matrix-ssh-known-hosts, its field hosts), where known-hosts-import files them.
    programs.ssh.acceptedHosts = vault.json "matrix-ssh-known-hosts" "hosts";

    # The projects live on the big data disk here, not in ~/Projects: pm,
    # pmc, the tmux project keys and the agent tools all look there.
    home.projectsDirectory = "${home}/${projectsSubdir}";

    # adb also signs in with the keys in this folder (files ending .adb_key):
    # the laptop's, which the Samsung on the USB cable here (RZ8N93CZ8NP)
    # trusts and mjolnir's own key it does not. Not in the store: copied by
    # hand from secrets/nebuchadnezzar-adbkey in the project folder.
    home.sessionVariables.ADB_VENDOR_KEYS = "${home}/.android/vendor-keys";

    programs.zsh.machines = hostData;   # ssh-<machine> for the machines this one may reach

    # Calendars and tasks from this machine's own Nextcloud.
    programs.vdirsyncer = {
      nextcloudUrl = "http://${net.self.ip}:${toString config.services.nextcloud.port}/remote.php/dav/";
      nextcloudUser = private.primary.user;
      nextcloudPassword = private.primary.password;
    };

    # "today", "tomorrow" instead of dates: the oracle calendar report
    # reads this, and date sums are what a small model gets wrong.
    programs.todoman.humanize = true;

    # `sm`: the music library lives here, on the local-storage drive
    # (musicLibrary), and the phone carries a copy. Every install (the music
    # room, the Deezer lists, `sm` on the laptop) lands in its Artists.
    # Syncthing keeps the whole library the same as the phone's SD Music,
    # both ways (matrix.machine.syncthing: music), so the mirror is off.
    services.storage-manager.music = {
      artistsPath = "${musicLibrary}/Artists";
      playlistsPath = "${musicLibrary}/playlists";
      # Loved tracks, playlists and favourite albums, every half hour.
      lists.enable = true;
      mirror =
        let phone = "ssh://${net.hosts.logos.user}@${net.hosts.logos.ip}:${toString net.hosts.logos.sshPort}${private.cardRoot}/Music";
        in {
          enable = false;         # true: sm music mirror copies to the phone instead of Syncthing
          target = "${phone}/Artists";
          playlistsPath = "${phone}/playlists";
          termux = true;          # Wi-Fi only, and not below 20% battery
          mpd.host = net.hosts.logos.ip;
        };
      room = {
        enable = true;
        homeserver = "http://${net.localhost}:${toString config.services.synapse.port}";
        owners = [ "@${admin}:${net.self.dns}" ];
      };
    };

    # ── Secrets, from the vault (this user's) ─────────────────────────────
    # The main SSH key pair, who may log in and the known host keys; its
    # public half also checks signed commits (git).
    programs.ssh.privateKey = vault."matrix-ssh-main".key;
    programs.ssh.publicKey = vault."matrix-ssh-main".pub;
    programs.ssh.authorizedKeys = vault."matrix-ssh-main".authorizedKeys;
    programs.ssh.knownHosts = vault."matrix-ssh-main".knownHosts;
    programs.ssh.knownHostsOld = vault."matrix-ssh-main".knownHostsOld;
    programs.git.allowedSigningKey = vault."matrix-ssh-main".pub;
    programs.glab.token = vault."gitlab.com".key;
    programs.glab.host = vault."gitlab.com".host;
    programs.codex.cliproxyapi.apiKey = vault."matrix-key-cliproxyapi".password;   # CLIProxyAPI's client key, for Codex
    # Syncthing: this machine's identity, and the devices it pairs with, by their id.
    services.syncthing.deviceKey = vault."matrix-syncthing-mjolnir".key;
    services.syncthing.deviceCert = vault."matrix-syncthing-mjolnir".cert;
    services.syncthing.deviceIds = {
      logos = vault."matrix-syncthing-logos".id;
      mjolnir = vault."matrix-syncthing-mjolnir".id;
      nebuchadnezzar = vault."matrix-syncthing-nebuchadnezzar".id;
    };
    programs.rclone.sections = cloud.remotes;   # rclone.conf for the Mega disk
    services.storage-manager.music.arl = vault."deezer.android.app".key;   # sm music's Deezer login
    services.storage-manager.music.room.password = vault."matrix-music".password;   # the music room's bot
  };

  # The NixOS release first installed here. Never change it.
  system.stateVersion = "25.05";
}
