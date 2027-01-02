# templates/TEMPLATE.nix — every module this repo has, and its settings.
#
# How to use it:
#   1. Copy this file to hosts/<name>/default.nix, and make its vault note
#      host-<name> (setup-vault-hosts.sh, or in Bitwarden with the fields
#      of the others). Replace <name> throughout this copy.
#   2. Uncomment the imports this machine uses: an imported module is on,
#      and brings what it needs with it.
#   3. Uncomment a setting only to change it, and only for an imported
#      module. Every line shows the default.
#   4. Run scripts/migrate-hosts.py <name> and verify the vault settings before removing the folder.
#
# Made by scripts/gen-template.sh from the modules themselves — run it
# again after changing a module, instead of editing this file by hand.
# <from secrets> means the default is a private value from the vault, hidden here.
{ config, pkgs, lib, inputs, system, pkgs-unstable, hostName, ... }@args:

let
  net = (import ../../matrix/helpers/network-helper.nix { }).forHost "<name>";
  user = vault."host-<name>".user;   # the main user: the user of this machine's vault item
  home = args.matrixPaths.home or "/home/${user}";
  vault = import ../../matrix/helpers/vault.nix { };   # the vault: vault.<item>.<field> (nx-vault list)
  me = vault."host-<name>";   # this machine's data: its vault note (setup-vault-hosts.sh makes it)
  hostData = import ../../matrix/helpers/host-data.nix { };   # every machine's data, from their vault notes
  homeOf = args.matrixPaths.homeOf or (machine: "/home/${hostData.${machine}.user.name}");   # another machine's home, from its vault note
in
{
  imports = [
    # Keep hibernation in /etc/nixos/hardware-configuration.nix and disko layouts in /etc/nixos/disk.nix.

    # ── Every machine ─────────────────────────────────────────────────────
    ../../modules/system/rules/sudo-rules.nix   # passwordless sudo: no rules until services.sudo.rules names sets
    ../../matrix/system/nx-vault                # the vault, fetched before every build (vault.<item> above)
    ../../matrix/system/machine.nix             # what kind of machine this is (matrix.machine below)

    # ── Matrix system (matrix/system) ─────────────────────────────────────
    # ../../matrix/system/agent-host                      # What the agent tools may do on this machine, over SSH
    # ../../matrix/system/drive-automount                 # Mounts an external drive only while something uses it
    # ../../matrix/system/drive-owner                     # Gives the main user ownership of external drives
    # ../../matrix/system/drive-recover                   # Brings an external drive back when it stops answering
    # ../../matrix/system/fct-watch                       # Logs file changes made by any program, not only your shell
    # ../../matrix/system/fingerprint-sudo                # Approve sudo over SSH with a reader on another computer
    # ../../matrix/system/log-reporter                    # Sends chosen lines from this host's JSON logs to Matrix rooms
    # ../../matrix/system/matrix                          # The `matrix` command, which checks every machine at once
    # ../../matrix/system/matrix-test                     # Build and test a checkout as root in a reserved NixOS VM
    # ../../matrix/system/openvpn                         # One OpenVPN connection at a time, from a .ovpn file (`matrix security shield vpn`)
    # ../../matrix/system/security-manager                # Watches this machine and its network, and logs events
    # ../../matrix/system/social                          # Give the reply tracker its accounts from the vault
    # ../../matrix/system/ssh-link                        # Keeps the SSH links to the other machines alive, and lets go of
    # ../../matrix/system/ssh.nix                         # The SSH server, and each machine this one may reach as a folder here
    # ../../matrix/system/storage-watch                   # Logs how full every physical disk is, and warns when one
    # ../../matrix/system/tailscale.nix                   # Joins the private network between all machines (the tailnet)
    # ../../matrix/system/tor                             # Everything this machine sends to the internet goes through Tor, at the flip of a switch
    # ../../matrix/system/voice                           # Talk to the agent: a recording in, the answer spoken back

    # ── Hardware ──────────────────────────────────────────────────────────
    # ../../modules/system/hardware/common/btrfs.nix      # Keeps every btrfs filesystem balanced on its own
    # ../../modules/system/hardware/common/desktop.nix    # Hardware support for a desktop PC
    # ../../modules/system/hardware/common/laptop.nix     # Hardware support for a laptop
    # ../../modules/system/hardware/common/zram.nix       # Compressed swap in RAM, used before any swap on the disk
    # ../../modules/system/hardware/fingerprint.nix       # The fingerprint reader, for sudo, login and the lock screen
    # ../../modules/system/hardware/gxfp                  # The driver for this laptop's Goodix GXFP5130 fingerprint sensor
    # ../../modules/system/hardware/nvidia.nix            # The closed NVIDIA driver, for a machine with an NVIDIA card

    # ── System apps ───────────────────────────────────────────────────────
    # ../../modules/system/apps/desktop                   # Hyprland by default, with Niri and Umbriel available at login
    # ../../modules/system/apps/display-manager/autologin.nix  # Logs the main user straight into Hyprland at boot
    # ../../modules/system/apps/display-manager/sddm.nix  # The SDDM graphical login screen
    # ../../modules/system/apps/docker                    # The Docker service and its command line
    # ../../modules/system/apps/earlyoom                  # Closes the biggest memory user before the machine freezes
    # ../../modules/system/apps/miracast                  # This machine's screen on a TV, or a phone's screen on this machine, over Miracast
    # ../../modules/system/apps/network/openvpn.nix       # Installs the OpenVPN client program. It sets up no tunnel itself
    # ../../modules/system/apps/network/wifi              # Keeps the Wi-Fi networks this machine joins in the vault, and brings
    # ../../modules/system/apps/openshell                 # The openshell command, signed in to the home server's OpenShell gateway
    # ../../modules/system/apps/plymouth                  # The boot splash screen, shown between the boot menu and the login
    # ../../modules/system/apps/printing                  # Printing with CUPS, and finding printers on the local network
    # ../../modules/system/apps/virt-manager              # Virtual machines with libvirt, QEMU and the virt-manager app
    # ../../modules/system/apps/virtual-box               # The VirtualBox app for virtual machines
    # ../../modules/system/apps/waydroid                  # Runs Android apps in a container (Waydroid)

    # ── System services ───────────────────────────────────────────────────
    # ../../modules/system/mounts/cloud.nix               # Each cloud account, or group of accounts, as one folder under /mnt
    # ../../modules/system/services/dpi-proxy             # A local proxy that gets blocked sites past the provider's filter,
    # ../../modules/system/services/snapcast              # Sends this machine's sound to the other machines, and plays theirs (`matrix voice`)
    # ../../modules/system/services/test-vm               # A pool of NixOS guests reserved on request by individual shells

    # ── Server apps ───────────────────────────────────────────────────────
    # ../../modules/server/agent                          # The model and tools shared by the assistant room and the voice service
    # ../../modules/server/agent-tools                    # The tools the agent can use (an MCP server)
    # ../../modules/server/anythingllm                    # A web app for chatting with AI models; the bots here ask it
    # ../../modules/server/assistant                      # A Matrix room where you ask the agent for anything
    # ../../modules/server/assistant/reminders.nix        # Tomorrow's events, posted in Matrix the evening before
    # ../../modules/server/cliproxyapi                    # The Claude and ChatGPT subscriptions as an OpenAI-, Claude- and Gemini-style API, with tool calls
    # ../../modules/server/deemix                         # A web app that downloads music from Deezer
    # ../../modules/server/focalboard                     # A web board for projects: cards in columns, like Trello
    # ../../modules/server/freshrss                       # A web RSS reader, using the NixOS FreshRSS service
    # ../../modules/server/karakeep                       # A web app that saves bookmarks and keeps a copy of each page
    # ../../modules/server/karakeep/rss.nix               # Files new RSS feed entries into Karakeep, tagged by feed
    # ../../modules/server/kdeconnect                     # A KDE Connect link to the phones, on a server with no screen
    # ../../modules/server/mailserver                     # Your own mail server, for addresses on your domains
    # ../../modules/server/metabase                       # A web app for charts and dashboards over your databases
    # ../../modules/server/music-gateway                  # Navidrome and MusicBrainz search over Tailscale
    # ../../modules/server/n8n                            # A web app for building automations ("workflows")
    # ../../modules/server/netdata                        # Live charts of this machine: CPU, memory, disks, containers
    # ../../modules/server/nextcloud                      # Your own cloud: files, calendars, contacts and tasks
    # ../../modules/server/nextcloud/agent-tools.nix      # Nextcloud as tools for the agent
    # ../../modules/server/nocodb                         # A web app that shows a database as spreadsheets you can edit
    # ../../modules/server/ntfy                           # A push notification server, and the Matrix push gateway for phones
    # ../../modules/server/ollama                         # Runs AI language models on this machine, for AnythingLLM
    # ../../modules/server/openshell                      # Claude Code and Codex on the subscriptions, in locked-down sandboxes
    # ../../modules/server/oracle                         # Scheduled AI reports, posted into Matrix rooms
    # ../../modules/server/planner                        # Turn Matrix room updates into Nextcloud events and tasks in OpenShell
    # ../../modules/server/rsshub                         # RSS feeds for sites that have none (RSSHub)
    # ../../modules/server/simplelogin                    # Email aliases: a new address for every site, all reaching your mailbox
    # ../../modules/server/social                         # List what still needs your answer in Nextcloud Tasks
    # ../../modules/server/stemdeck                       # Splits songs into vocals, drums, bass and more, in the browser
    # ../../modules/server/superproductivity              # A to-do list and time tracker in the browser
    # ../../modules/server/synapse                        # The Matrix homeserver that every bridge here plugs into
    # ../../modules/server/synapse/agent-tools.nix        # The user's chats as tools for the agent
    # ../../modules/server/synapse/artificial-analysis.nix  # Every new AI model Artificial Analysis lists, one
    # ../../modules/server/synapse/discord.nix            # The mautrix-discord bridge: your Discord DMs and servers as Matrix
    # ../../modules/server/synapse/github.nix             # Posts news from GitHub repositories and GitLab projects into
    # ../../modules/server/synapse/gmessages.nix          # The mautrix-gmessages bridge: SMS/RCS from Google Messages
    # ../../modules/server/synapse/karakeep-links.nix     # Matrix links and files saved to Karakeep, tagged by room
    # ../../modules/server/synapse/linkedin.nix           # The mautrix-linkedin bridge: LinkedIn messages as Matrix rooms
    # ../../modules/server/synapse/logs.nix               # A small web endpoint that posts log lines into Matrix rooms
    # ../../modules/server/synapse/mail-fetch.nix         # Pulls mail from IMAP accounts into Postmoogle
    # ../../modules/server/synapse/matrix.nix             # Every log of every machine (`matrix log`) in one Matrix room
    # ../../modules/server/synapse/message-log.nix        # Writes every chat message Synapse stores to a JSON log
    # ../../modules/server/synapse/postmoogle.nix         # The Postmoogle email bridge: mail in and out of Matrix rooms
    # ../../modules/server/synapse/room-analyzer.nix      # Runs each message in chosen rooms through that room's prompt
    # ../../modules/server/synapse/rss.nix                # The RSS bridge: RSS and Atom feeds as Matrix rooms, one per feed
    # ../../modules/server/synapse/signal.nix             # The mautrix-signal bridge: Signal chats as Matrix rooms
    # ../../modules/server/synapse/sms.nix                # The SMS bridge: the texts of every phone Nixup configures, as Matrix rooms (appservice)
    # ../../modules/server/synapse/whatsapp.nix           # The mautrix-whatsapp bridge: WhatsApp chats as Matrix rooms
    # ../../modules/server/t3code                         # T3 Code, the control plane for coding agents, in an OpenShell sandbox on this machine
    # ../../modules/server/taiga                          # A web app for planning projects: backlogs, sprints, boards
    # ../../modules/server/vaultwarden                    # A password server for the Bitwarden apps, over HTTPS, in one of two ways:
    # ../../modules/server/wazuh                          # A security monitor (SIEM) for the logs of your machines
  ];

  networking.hostName = "<name>";                         # also picks its vault note host-<name>

  # ── Every machine ───────────────────────────────────────────────────────
  # What all the machines have.

  # Create a private key with matrix vault key add demo --generate hex:64.
  # Use vault."key-demo".key in the service. Refresh it with matrix vault create-key demo.
  # matrix config <name> uses the local vault copy. Run matrix vault pull to see changes made elsewhere.
  # Run matrix config <name> --pick to choose a section with fzf.
  # Run matrix config <name> --nvim to edit several files. Enter opens one.
  # Press Backspace or - in Normal mode to see all configs again with unsaved edits intact.
  # Use :wqa to save all edits together or :cq to cancel the session.
  # Run matrix config <name> main/matrix to edit host, user and matrix.machine settings.
  # Set top-level "enabled": false to exclude this host from Matrix. Rebuild active peers.
  # Under host, "adbKey-vault": "key-<name>-adb" reads only the public key in pub.
  # Under user, "password-vault": "key-<name>-password" uses this host's stored password.
  # Use "hashedPassword-vault": "key-<name>-hashed-password" for a stored hash.
  # Run matrix config <name> main/host to edit the root Nix module.
  # After mounting a music disk by UUID, choose its artist tree in storage-manager.
  # Example for the home module: services.storage-manager.music.artistsPath = "/mnt/ssd/Musics/Artists";
  # For the one-time copy on mjolnir, see scripts/music-ssd.py and the README.
  # The optional ext4 preparation step erases the selected NTFS partition after confirmation.
  # From the development checkout, run bash scripts/prepare-music-ssd.sh --on-mjolnir /mnt/empty-ssd.
  # With the SSD mounted, import modules/server/music-gateway for tailnet OpenSubsonic clients.
  # services.music-gateway = { user = "riley"; requestUsers = [ "riley" ]; };
  # On the vault server, this also allows requests by the shared login-server-admin account.
  # The music disk stays mounted. Other drives retain their idle timers.
  # In matrix/system/security-manager, set "proton-key-vault" to "key-wireguard-proton-demo"
  # to use that vault item for automatic Proton VPN on untrusted Wi-Fi.
  # Store the full Proton .conf in the item's hidden config field. A key pair alone lacks the endpoint.
  # Set "protonAutoConnect" to false for direct Wi-Fi by default. Monitor can override it.
  # Run matrix config <name> modules/home-manager/apps/glab and set "token-vault" to "key-demo".
  # Set "enabled" to false to keep its settings without the import. Save with :wq.
  # The editor previews new options. The next matrix build updates all saved modules.
  # In system/security-manager, "bootBackfill": null inherits from main/host or defaults to 10.

  # What kind of machine this is (matrix/system/machine.nix), in plain values: the flake and the
  # other machines read it straight from this file. system: "nixos", "android" (a phone) or "nix";
  # architecture: "x86_64" or "aarch64".
  matrix.machine = {
    system = "nixos";
    architecture = "x86_64";
    access = "all";   # the machines it may reach: "all", "none", or a list like [ "mjolnir" ]
    # To approve sudo here with the laptop's reader, import matrix/system/fingerprint-sudo on both.
    # Run matrix vault create-key fingerprint-sudo on the laptop before rebuilding this server.
    # sudoReaders = [ "laptop" ];
    batteryExist = false;
    consumableNetwork = false;
    sync = { continueOnMobileData = true; continueOnBattery = true; minBatteryPercent = 0; };
  };

  # What the other machines read, plain values in matrix.machine too: its Syncthing folders by id (a folder
  # syncs between every machine that lists the same id, each at its own path), the rsync pairs and borg
  # backups it runs, and its named logs. Paths are written out in full (homeOf: another machine's home).
  # matrix.machine.syncthing = {
  #   claude = { path = "${home}/.claude/"; ignore = [ "/.credentials.json" ]; };
  # };
  # matrix.machine.sync.pairs = [
  #   {
  #     name = "<name>-pictures-to-mjolnir";
  #     source = { path = "${home}/Pictures"; };
  #     target = { host = "mjolnir"; path = "${homeOf "mjolnir"}/Storage/Pictures"; };
  #     interval = "1h";
  #   }
  # ];
  # matrix.machine.logs.logPaths = [ { name = "sync-backup"; path = "${home}/.local/share/matrix/<name>-sync_backup_logs.json"; } ];

  # Run matrix shell config in a Matrix checkout or use
  # matrix shell config --path Matrix/branches/main to edit that branch.
  # The host's ~/Matrix stays read-only at /sandbox/Matrix for comparison.
  # Inside, use system-helper hosts and system-helper journalctl -b -p err.
  # Read a host file with system-helper read /etc/os-release. It prints a private
  # copy's path and also works for files on mounted devices in the path picker.
  # curl, Git and glab can reach public sites on ports 80 and 443.
  # Try curl -fsSI https://example.org/ inside the config shell.
  # For an allowed phone, use system-helper --host PHONE sm list-volumes all
  # or system-helper --host PHONE adb nixup log mpd over an existing ADB connection.
  # Remote checks follow matrix.machine.access. Apply live repairs on the host.
  # To allow screenshots and launcher checks for one reachable phone on this computer,
  # matrix.systemHelper.androidUi = [ "logos" ];
  # In the config shell, system-helper --host logos adb screenshot prints a private PNG path.

  # Import ../../matrix/system/matrix-test for on-demand NixOS test guests.
  # services.test-vm.user = user;
  # services.test-vm.peers.builder = { inherit (net.peers.builder) ip user sshPort; };
  # matrix-test build uses a headless VM. Request a desktop with matrix-test start desktop.
  # On a graphical host, matrix-test view --pick shows running desktops on trusted hosts.
  # The viewer opens in the background. Add --log to keep it in the terminal and see logs.
  # Closing the shell that started the guest frees it and preserves its disk.

  # With matrix/system/matrix, `ls | matrix-copy` or `matrix-copy < file.md`
  # copies here and to available clipboards on trusted machines that allow
  # each other access through matrix.machine.access. Ordinary copies from
  # tools such as `gh` and `ls | xsel --clipboard --input` use the same group.
  #
  # `matrix build mjolnir --stop` stops any build, update, security update or
  # cleanup on mjolnir. All four commands accept --stop and protect installation.
  # `matrix build mjolnir --stop-force` can leave the system partly configured.
  #
  # With matrix/system/matrix, `matrix clean --report` shows space by category.
  # Preview routine cleanup with `matrix clean --dry-run`. It collects unused
  # Nix files, deduplicates the store, applies temporary-file rules and removes
  # dangling Docker images and eligible build cache older than seven days.
  # `matrix clean --deep` also removes unused tagged images, Nix generations
  # older than 30 days and archived logs beyond 14 days or 1G. Only a local
  # deep cleanup permanently empties home Trash on the system disk.
  # `matrix clean --openshell` lets you review and select obsolete environments.
  # Both modes accept --dry-run. The timer runs routine cleanup only.
  # Cleanup defers during builds, updates, activation and Docker imports.
  # The timer retries each minute while the disk is full and keeps Trash.
  # If space is low before a build, collect only unreferenced Nix files.
  # services.matrix.minBuildFreeGiB = 15;
  # To check / every minute and clean locally once usage goes above 94%, set
  # services.matrix.cleanAbovePercent = 94;

  # List local Wi-Fi, Bluetooth, audio devices and Tailscale state.
  # matrix connections --json
  # Stream local panel readings as JSON lines every two seconds.
  # matrix monitor --bar --json
  # Preview a paused security schedule alongside a running job.
  # matrix monitor --bar --json --demo
  # Follow Caffeine on one reachable device. Add --demo for one offline sample.
  # matrix monitor --caffeine --host logos --json
  # Read local CPU, GPU and battery temperatures in Celsius for a panel.
  # matrix monitor --temperatures --json
  # Follow FCT progress and new file changes across hosts. Add --demo for sample jobs.
  # matrix monitor --tab files --json
  # List the commands available on each connected machine, including phones.
  # matrix monitor --tab commands --json
  # In `matrix monitor --tab security`, Outside shows where port knocks
  # arrived and the MAC addresses recorded on the local link. No fix yet
  # lists open reports, then recent security updates in green.
  # The timer waits under resource pressure and defers expensive local builds.
  # Skip scheduled checks for one hour with matrix security-update --pause
  # or four hours with --pause 4. Use --status to check and --resume to end it.
  # Review matrix security-update --log and run matrix security-update by hand
  # if a fix keeps waiting for the binary cache.
  # services.matrix.securityUpdates.enable = true;

  # The system Nix daemon runs local builders separately from pmc.slice.
  # To reduce parallelism further on a small host, override these defaults.
  # nix.settings.max-jobs = 2;
  # nix.settings.cores = 4;
  # systemd.services.nix-daemon.serviceConfig = {
  #   CPUQuota = "800%";
  #   MemoryHigh = "25%";
  #   MemoryMax = "40%";
  #   MemorySwapMax = "4G";
  # };

  # The main user: its name and password from the vault (the item
  # host-<name>), its full name from its vault note host-<name>. A plain password
  # lands in /nix/store as it is, where every program on the machine can
  # read it: fine on a machine only you use. A machine on the open internet
  # takes hashedPassword instead (`mkpasswd -m yescrypt`).
  users.users.${user} = {
    isNormalUser = true;
    description = me.fullName or "";   # the full name, from its vault note
    # networkmanager: change Wi-Fi. wheel: may use sudo. adbusers: may talk
    # to Android phones over USB (below).
    extraGroups = [ "networkmanager" "wheel" "adbusers" ];
    shell = pkgs.zsh;
    # Its services run without a login: user services start at boot and
    # survive logout, like system services.
    linger = true;
    password = vault."host-<name>".password;
    # uid = 1001;   (a fixed user id, when a drive's mount options need one)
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
  services.xserver.xkb = lib.mkIf config.services.xserver.enable { layout = "tr"; variant = ""; };   # a desktop's keyboard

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
  # The ports the user's home-manager apps ask for (KDE Connect, Syncthing,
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

  # ── Settings of the system modules ──────────────────────────────────────

  # ---- matrix/system/agent-host ----------------------------------------
  # services.agent-host.actions.backups = true;           # List syncs and backups (matrix sync config) and start one now
  # services.agent-host.actions.convert = true;           # Convert documents, images, audio and video; the result goes next to the…
  # services.agent-host.actions.files = true;             # List, find, read (not keys or secrets), newest files, space used, virus scan
  # services.agent-host.actions.info = true;              # Status: battery, network, public IP, internet, uptime, sleep/wake history,…
  # services.agent-host.actions.logs = true;              # matrix log and matrix status, read here (they fan out to every host)
  # services.agent-host.actions.music = true;             # sm music search and sm music install (needs the storage manager here)
  # services.agent-host.actions.power = true;             # Lock, suspend, hibernate, power off, restart (polkit rule for the main user)
  # services.agent-host.actions.projects = true;          # The git projects under projectsDir: list, recent commits, status, one commit
  # services.agent-host.actions.usb = true;               # List removable drives, mount and unmount them (udisks, polkit rule for the…
  # services.agent-host.denyRead = [ … ];                 # Files whose contents are never read out, as shell patterns
  # services.agent-host.officeConversions = true where the host imports the desktop (modules/system/apps/desktop);  # Add LibreOffice, for documents to and from PDF, DOCX and ODT
  # services.agent-host.projectsDir = <the main user's home.projectsDirectory (<home>/Projects)>;  # Folder of the git projects the projects action reads

  # ---- matrix/system/drive-automount -----------------------------------
  # services.drive-automount.drives = [ ];                # Mount points to mount only while they are used
  # services.drive-automount.idleTimeout = "2min";        # How long a drive stays mounted after the last file on it is closed

  # ---- matrix/system/drive-owner ---------------------------------------
  # services.drive-owner.drives = [ ];                    # Mount points to give to the main user
  # services.drive-owner.ownMountRoot = true;             # Make /mnt itself belong to the user (not what is inside)
  # services.drive-owner.umask = "022";                   # File permissions on exFAT/FAT/NTFS drives, as a umask

  # ---- matrix/system/drive-recover -------------------------------------
  # services.drive-recover.drives = [ ];                  # Mount points the helper may unmount and mount again
  # services.drive-recover.resetUsb = true;               # Reset the drive's USB connection when the disk does not answer reads
  # services.drive-recover.settleSeconds = 60;            # How long to wait for the disk to show up again
  # services.drive-recover.usbAutosuspend = false;        # Let the kernel power down idle USB disks

  # ---- matrix/system/fct-watch -----------------------------------------
  # services.fct-watch.burstSeconds = 1;                  # Changes this close together count as one burst
  # services.fct-watch.extraIgnore = [ ];                 # More paths to skip, added to ignore
  # services.fct-watch.ignore = [ … ];                    # Paths to skip. ~/ is the home folder; * matches anything
  # services.fct-watch.ignoreCommands = [ ];              # Programs whose changes are not logged
  # services.fct-watch.logPath = "${homeDirectory}/.local/share/matrix/${hostName}-file_watch.json";  # Where the log is written, one JSON record per line
  # services.fct-watch.maxBytes = 16777216;               # Log size that starts a new file
  # services.fct-watch.maxRecordsPerMinute = 300;         # Most records written per minute
  # services.fct-watch.paths = [ <the main user's home folder> ];  # Folders to watch, with everything inside them

  # ---- matrix/system/log-reporter --------------------------------------
  # services.log-reporter.dedupeSeconds = 300;            # Collapse identical messages seen within this many seconds
  # services.log-reporter.defaultTemplate = "[{service}] {command} {name}: {status}{data}";  # Message text for sources that set no template
  # services.log-reporter.endpoint = "http://<host>:8010";  # Address of the server's log endpoint (synapse.bridges.logs)
  # services.log-reporter.intervalSeconds = 30;           # Seconds between two reads of the log files
  # services.log-reporter.notifyOn = [ "error" "critical" "warning" ];  # Levels that notify you
  # services.log-reporter.sources = [ ];                  # Log files to send to Matrix rooms
  #   each entry has:
  #     exclude = { };                                    # Field values that drop a record even when match took it
  #     fields = [ ];                                     # Record fields to show below the message, in colour
  #     level = null;                                     # One fixed level for every record of this source
  #     levelField = "status";                            # Record field that sets the level, through levelMap
  #     levelMap = { … };                                 # Which level each field value stands for
  #     match = { };                                      # Field values a record needs to be sent
  #     name = …;                                         # Room to post to: the lines go to the room Log: <name>
  #     path = …;                                         # Log file to follow, one JSON record per line
  #     style = null;                                     # A built-in one-line message instead of template, fields and level
  #     template = null;                                  # Message text, with {field} replaced from the record
  # services.log-reporter.statePath = <under the user's state directory>;  # Where the read position in each file is remembered
  # services.log-reporter.timeout = 30;                   # Seconds to wait on the endpoint before giving up a line
  # services.log-reporter.token = "";                     # The token the log endpoint checks; without it every line is rejected

  # ---- matrix/system/machine.nix ---------------------------------------
  # matrix.machine.access = "none";                       # The machines this one may reach: "all" (every machine), "none", or a list…
  # matrix.machine.architecture = "x86_64";               # The machine's processor: x86_64 (a PC), aarch64 (64-bit ARM: phones, Apple…
  # matrix.machine.batteryExist = false;                  # Whether the machine runs on a battery (a laptop, a phone)
  # matrix.machine.consumableNetwork = false;             # Whether the machine can be on mobile data (a phone, or a laptop on a…
  # matrix.machine.logs.logPaths = [ ];                   # This machine's named logs: matrix log <name> reads the file at path on it,…
  # matrix.machine.logs.loggerTargets = [ ];              # Journal logs matrix-logger copies into files here: the lines selector…
  # matrix.machine.sudoReaders = [ ];                     # Machines whose fingerprint readers may approve sudo here over SSH
  # matrix.machine.sync.backups = [ ];                    # The borg backups this machine runs: each archives source into the borg…
  # matrix.machine.sync.continueOnBattery = true;         # Whether sync pairs and backups run while it is on battery
  # matrix.machine.sync.continueOnMobileData = true;      # Whether sync pairs, backups and Syncthing run while it is on mobile data
  # matrix.machine.sync.hotspotHost = null;               # Follow this Android host's rules on the Wi-Fi hotspot named after it
  # matrix.machine.sync.maxMobileSyncBytes = null;        # Largest pending mobile transfer in bytes (1073741824 for 1 GiB)
  # matrix.machine.sync.minBatteryPercent = 0;            # Below this battery level, sync pairs and backups wait for the charger
  # matrix.machine.sync.pairs = [ ];                      # The rsync pairs this machine runs: each copies a source folder or file to…
  # matrix.machine.sync.pauseOnDataSaver = false;         # Pause sync when Android's Data Saver is enabled, including on Wi-Fi
  # matrix.machine.syncthing = { };                       # This machine's Syncthing folders, by id
  #   each named entry has:
  #     fatDrive = false;                                 # Whether the folder is on an exFAT or FAT drive, which keeps no permissions…
  #     ignore = [ ];                                     # Patterns this machine leaves out of the folder, written to its .stignore
  #     path = …;                                         # Where this machine keeps the folder
  #     requireMount = "";                                # The drive the folder is on: a rebuild sets the folder up only while that…
  # matrix.machine.system = "nixos";                      # What the machine runs: NixOS, Android (a phone, configured by Nixup), or…

  # ---- matrix/system/matrix --------------------------------------------
  # services.matrix.cleanAbovePercent = null;             # Run matrix clean when the system disk exceeds this percent used
  # services.matrix.logPaths = <matrix.machine.logs.logPaths in this machine's host file>;  # Named JSON logs matrix log <name> can read
  #   each entry has:
  #     name = …;                                         # What to type: matrix log <name>
  #     path = …;                                         # Full path to this host's JSON log file
  # services.matrix.logger.directory = "~/.local/share/matrix/<host>-journalctllogs";  # Folder for the files of targets that set no path of their own
  # services.matrix.logger.enable = false;                # Turn on matrix-logger, which copies chosen journal logs into files
  # services.matrix.logger.maxBytes = 16777216;           # Size in bytes at which a file is rolled over
  # services.matrix.logger.retrySeconds = 30;             # How long a follower waits before reconnecting to the journal
  # services.matrix.logger.targets = <matrix.machine.logs.loggerTargets in this machine's host file>;  # Journal logs to copy into files
  #   each entry has:
  #     name = …;                                         # Name of the log, as in matrix log <name>
  #     path = null;                                      # Where to write this target, as JSON records
  #     selector = …;                                     # journalctl selector, e.g. "-t matrix-sync-backup-manager"
  # services.matrix.minBuildFreeGiB = 15;                 # Minimum free GiB on the Nix store filesystem before a Matrix build
  # services.matrix.monitor.enable = true;                # Build matrix monitor, the live screen, and the agent it starts here
  # services.matrix.securityUpdates.calendar = "*-*-* *:40:00";  # When to check for security fixes, in systemd calendar format
  # services.matrix.securityUpdates.enable = true;        # Run automatic security updates as the main user

  # ---- matrix/system/nx-vault ------------------------------------------
  # programs.nx-vault.keyMakers = { };                    # Keys matrix vault create-key <name> makes and puts into the vault by…
  #   each named entry has:
  #     description = …;                                  # What it makes, in one line (matrix vault create-key lists it)
  #     program = …;                                      # Makes the key: does what making it takes, talking to the person on the…
  # programs.nx-vault.server = "<host>";                  # The machine whose Vaultwarden is the vault, by its name (hosts/<name>)
  # programs.nx-vault.servers = [ "https://<server>.<tailnet>.ts.net/vault" "https://vault.bitwarden.com" ];  # The vaults a build reads, in order: the first one that answers is used

  # ---- matrix/system/openvpn -------------------------------------------
  # programs.matrix-vpn.stateDir = "/var/lib/matrix/openvpn";  # Where the kept configs are
  # programs.matrix-vpn.users = [ <the main user, from its vault note host-<name>> ];  # Users who may connect and disconnect without sudo (the group matrix-vpn)

  # ---- matrix/system/security-manager ----------------------------------
  # services.security-manager.bootBackfill = 10;          # How many past boots to record on the watcher's first run
  # services.security-manager.logPath = "~/.local/share/matrix/<host>-network_device_log.json";  # File every watcher event is appended to, one JSON record per line
  # services.security-manager.namesPath = "<stateDir>/<host>-network_device_names.json";  # Friendly names for MAC addresses
  # services.security-manager.networkScanInterval = "5min";  # How often the network-device watcher scans the local network
  # services.security-manager.notify.enable = true on a host that imports the desktop;  # Pop up every security alert, from every machine, on this desktop
  # services.security-manager.proton-key-vault = <host key with NetworkManager, then key-wireguard-proton-main_free on Matrix VPN clients>;  # Vault key for automatic Proton WireGuard on untrusted Wi-Fi
  # services.security-manager.protonAutoConnect = true;    # Connect Proton VPN on untrusted Wi-Fi by default
  # services.security-manager.retryDelay = "10s";         # How long to wait before restarting a watcher that failed
  # services.security-manager.stateDir = "~/.local/share/matrix/security-manager";  # Where the device inventory lives
  # services.security-manager.statePath = "<stateDir>/<host>-network_devices.json";  # This host's device inventory: first seen, last seen, join count
  # services.security-manager.user = <the host's main user>;  # Who owns the watchers' state files
  # services.security-manager.watchers = [ "access" "boot" "build" "network-device" "password" ];  # Which watchers to run

  # ---- matrix/system/ssh-link ------------------------------------------
  # services.ssh-link.aliveInterval = 5;                  # Seconds between keepalives on a shared connection
  # services.ssh-link.downAfter = 2;                      # Missed checks in a row before a machine counts as down. 2 means one lost…
  # services.ssh-link.interval = 5;                       # Seconds between two checks of every machine
  # services.ssh-link.keepConnections = true;             # Keep one shared SSH connection open to every reachable machine

  # ---- matrix/system/ssh.nix -------------------------------------------
  # services.ssh.allowedHosts = <this host, and every host that may reach it (matrix.machine.access in their host files)>;  # Machines that may log in here, by their name (hosts/<name>)
  # services.ssh.extraAllowedAddresses = [ "127.0.0.1" ];  # Addresses allowed besides allowedHosts, single or CIDR. 127.0.0.1 lets a…
  # services.ssh.mounts.enable = true;                    # Mount each reachable machine's home folder at /mnt/ssh-<name>
  # services.ssh.ownHostKey = null;                       # A host key of its own, for a machine whose group has no key pair (a test…
  # services.ssh.passwordLogin = false;                   # Allow logging in over SSH with a password, not only a key
  # services.ssh.port = <sshPort in this machine's vault note host-<name>>;  # Port the SSH server listens on
  # services.ssh.privateKey = …;                          # The private half of this machine's key pair: its host key (and on a phone,…
  # services.ssh.publicKey = …;                           # The public half of that key pair
  # services.ssh.tailnetOnly = true;                      # Open the SSH port on the tailnet (tailscale0) only

  # ---- matrix/system/storage-watch -------------------------------------
  # services.storage-watch.exclude = [ ];                 # Disks to leave alone, by mount point or by device
  # services.storage-watch.failPercent = 95;              # How full a disk is, in percent used, when it counts as almost full
  # services.storage-watch.intervalSeconds = 60;          # Seconds between two looks at every disk
  # services.storage-watch.logPath = "${homeDirectory}/.local/share/matrix/${hostName}-storage_watch.json";  # Where every record is also written, one JSON line each
  # services.storage-watch.notify = true where the host imports the desktop (modules/system/apps/desktop);  # Show a desktop popup for each new low-disk record, from any machine
  # services.storage-watch.remindHours = 6;               # Hours between two records about a disk that stays low
  # services.storage-watch.reportHours = 24;              # Hours between two records about a disk that is fine
  # services.storage-watch.warnPercent = 90;              # How full a disk is, in percent used, when it counts as low

  # ---- matrix/system/tailscale.nix -------------------------------------
  # programs.tailscale.authKey = "";                      # The auth key this machine logs in to the tailnet with
  # programs.tailscale.tailnetOnly = true;                # Take connections from the tailnet only

  # ---- matrix/system/tor -----------------------------------------------
  # programs.matrix-tor.atBoot = false;                   # Turn Tor on at every start
  # programs.matrix-tor.localNetworks = [ "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "169.254.0.0/16" "100.64.0.0/10" "224.0.0.0/4" "255.255.255.255/32" ];  # IPv4 networks that never go through Tor (Tor could not reach them): the…
  # programs.matrix-tor.localNetworks6 = [ "fe80::/10" "fc00::/7" "ff00::/8" ];  # The same for IPv6: link-local, local (the tailnet's too) and multicast
  # programs.matrix-tor.order = "first";                  # Where Tor goes when the VPN is up too: "first" (this machine → Tor → VPN →…
  # programs.matrix-tor.priority = 5150;                  # Priority of the rule that sends Tor's own connections to that table;…
  # programs.matrix-tor.stateDir = "/var/lib/matrix/tor";  # Where the switch and the order are kept; the group matrix-vpn may write to…
  # programs.matrix-tor.table = 9040;                     # Routing table that holds the Wi-Fi's or cable's way out for Tor's own…
  # programs.matrix-tor.users = [ <the main user, from its vault note host-<name>> ];  # Users who may switch Tor without sudo (the group matrix-vpn) and talk to…

  # ---- matrix/system/voice ---------------------------------------------
  # services.voice.address = <this host's Tailscale address>;  # Address it listens on: the tailnet one, so nothing on the home network…
  # services.voice.allowedHosts = <this host, and every host that may reach it (matrix.machine.access in their host files)>;  # Machines that may use it, by their name (hosts/<name>)
  # services.voice.extraAllowedAddresses = [ "127.0.0.1" ];  # Addresses allowed besides allowedHosts
  # services.voice.port = 8013;                           # Port the voice service listens on (type it into the phone app with the…
  # services.voice.stt.beamSize = 5;                      # Beam size: higher is a little more accurate and slower; 1 is fastest
  # services.voice.stt.computeType = "int8";              # Number format for the model: int8 is fastest on a CPU, float16 on a GPU
  # services.voice.stt.cpuThreads = 0;                    # CPU threads for Whisper; 0 lets it decide
  # services.voice.stt.device = "cpu";                    # Where Whisper runs. cpu by default: the GPU belongs to Ollama, and CUDA…
  # services.voice.stt.languages = [ "tr" "en" ];         # Languages that can be heard, the first being the default
  # services.voice.stt.model = "medium";                  # Whisper model that turns speech into text (faster-whisper name). medium…
  # services.voice.stt.prompt = "Takvim, görevler, mailler, tool'lar, agent, Mjolnir, Logos, Nebuchadnezzar, Nextcloud, Matrix, WhatsApp, Signal, Tailscale.";  # Words to expect, so Whisper spells them right
  # services.voice.token = "";                            # Access key the app must send as well (Bearer), when not empty
  # services.voice.tts.lengthScale = null;                # Speaking speed: below 1 is faster, above 1 slower
  # services.voice.tts.maxSpokenChars = 700;              # Longest answer read aloud, in characters; the rest stays on the phone's…
  # services.voice.tts.voices = { en = "en_US-lessac-medium"; tr = "tr_TR-dfki-medium"; };  # Piper voice for each language, by name

  # ---- modules/system/hardware/common/btrfs.nix ------------------------
  # hardware.btrfs.autoBalance.dataUsage = [ 5 10 20 30 50 ];  # The steps for data block groups: each balances the groups at most this…
  # hardware.btrfs.autoBalance.interval = "weekly";       # When the balance runs, as a systemd calendar time
  # hardware.btrfs.autoBalance.metadataUsage = [ 5 10 ];  # The steps for metadata block groups, the same way

  # ---- modules/system/hardware/common/zram.nix -------------------------
  # hardware.zram.memoryPercent = 50;                     # How big the zram area may grow, as a percent of RAM

  # ---- modules/system/hardware/gxfp ------------------------------------
  # hardware.gxfp.enrollments = { };                      # Each user's enrolled fingers, as the base64 tarball the vault item…
  # hardware.gxfp.psk = "";                               # The fingerprint sensor's key (TLS-PSK), as 64 hex characters

  # ---- modules/system/apps/desktop -------------------------------------
  # programs.desktop.filePicker = true;                   # Use the terminal file picker for "open file" dialogs
  # programs.desktop.nixInterruptUser = null;             # User who can interrupt Nix build workers with the desktop shortcuts

  # ---- modules/system/apps/display-manager/autologin.nix ---------------
  # programs.autologin.user = …;                          # The user logged straight into Hyprland at boot: the machine's main user

  # ---- modules/system/apps/docker --------------------------------------
  # programs.docker.users = [ ];                          # Users added to the docker group, so docker works for them without sudo

  # ---- modules/system/apps/earlyoom ------------------------------------
  # programs.earlyoom.avoidPattern = "(^|/)(Hyprland|niri|umbriel|quickshell|dms|ghostty|tmux|sshd|systemd|dbus-broker|greetd)$";  # Programs to close last: a pattern matched on the process name
  # programs.earlyoom.enableNotifications = true;         # Show a desktop notification when a program was closed
  # programs.earlyoom.freeMemThreshold = 15;              # Available RAM threshold in percent for closing programs
  # programs.earlyoom.freeSwapThreshold = 90;             # Free swap threshold in percent for closing programs
  # programs.earlyoom.preferPattern = "(^|/)(rustc|cc1|cc1plus|clang([+][+])?(-[0-9]+)?|ld|ld[.]lld|lld|rust-lld|lto1)$";  # Programs to close first: a pattern matched on the process name
  # programs.earlyoom.reportInterval = 0;                 # Seconds between routine memory reports in the journal; 0 is off

  # ---- modules/system/apps/miracast ------------------------------------
  # programs.miracast.launcher = true;                    # Add "Cast screen" and "Show a phone's screen" to the app launcher
  # programs.miracast.receive.audio = true;               # Play the sender's sound here too, not only its picture
  # programs.miracast.receive.extraArgs = [ ];            # More options for miracle-sinkctl (miracle-sinkctl --help lists them)
  # programs.miracast.receive.interface = "";             # The Wi-Fi card to receive on
  # programs.miracast.receive.package = pkgs.miraclecast;  # MiracleCast, which makes this machine a Miracast screen
  # programs.miracast.receive.passwordless = true;        # Let user start receiving with no sudo password, so the app launcher's…
  # programs.miracast.receive.port = 7236;                # UDP port the picture's stream arrives on (MiracleCast's default)
  # programs.miracast.receive.wifidArgs = [ ];            # More options for miracle-wifid
  # programs.miracast.send.package = pkgs.gnome-network-displays;  # The app that casts this screen (GNOME Network Displays)
  # programs.miracast.terminal = [ "ghostty" "-e" ];      # The terminal miracast receive opens when it has none (the app launcher's…
  # programs.miracast.user = …;                           # The machine's main user: whose desktop shows a received screen when sudo…

  # ---- modules/system/apps/network/wifi --------------------------------
  # programs.wifi.networks = { };                         # The Wi-Fi networks to add where this machine has no profile for them, by…
  # programs.wifi.user = …;                               # The user nx-vault runs as, to file the networks NetworkManager saves into…
  # programs.wifi.vaultItem = "config-wifi";       # The vault item the networks NetworkManager saves are filed into

  # ---- modules/system/apps/openshell -----------------------------------
  # programs.openshell.port = 8016;                       # Port of the server's gateway: services.openshell.port there
  # programs.openshell.reachable = …;                     # The machines this one may reach, by name: the server must be one of them
  # programs.openshell.server = "<host>";                 # The machine whose OpenShell gateway this one uses, by its name…
  # programs.openshell.serverDnsName = …;                 # The server's MagicDNS name, where this machine reaches its gateway and T3…
  # programs.openshell.t3code.port = 3773;                # Port T3 Code answers on at the server (services.t3code.port there), for…
  # programs.openshell.t3code.sandbox = "t3";             # T3 Code's sandbox on the server (services.t3code.sandboxName there), for…
  # programs.openshell.user = …;                          # The main user, who gets the gateway's client certificate

  # ---- modules/system/apps/plymouth ------------------------------------
  # programs.plymouth.silentBoot = true;                  # Hide kernel and startup messages so they do not cover the splash
  # programs.plymouth.theme = "rings";                    # Name of the splash theme to show
  # programs.plymouth.themePackages = [ (pkgs.adi1090x-plymouth-themes.override { selected_themes = [ "rings" ]; }) ] when `theme` is left at "rings", and [ ] otherwise;  # Packages that add more splash themes

  # ---- modules/system/apps/virt-manager --------------------------------
  # programs.virt-manager.user = …;                       # The main user, who may run virtual machines (the libvirtd and kvm groups)

  # ---- modules/system/apps/virtual-box ---------------------------------
  # programs.virtual-box.user = …;                        # The main user, who may run virtual machines (the vboxusers group)

  # ---- modules/system/mounts/cloud.nix ---------------------------------
  # services.cloud-mounts.disks = [ ];                    # The sections to mount, each at /mnt/cloud-<title>
  # services.cloud-mounts.sections = [ ];                 # The mounts' rclone.conf sections: each account, and each group's union
  #   each entry has:
  #     plainPass = false;                                # Its pass is plain (from the vault), and obscured when copied into place
  #     settings = …;                                     # The remote's settings (type, user, pass, …), each written as key = value
  #     title = …;                                        # The remote's name, the section's [title]
  # services.cloud-mounts.user = …;                       # The user the files on the disks belong to: the machine's main user

  # ---- modules/system/rules/sudo-rules.nix -----------------------------
  # services.sudo.rules = [ ];                            # Names of the sets (from sets) that need no sudo password
  # services.sudo.sets = { };                             # Named sets of commands that rules can pick, each a list of commands
  # services.sudo.user = …;                               # The main user, who may run the chosen commands with no password

  # ---- modules/system/services/dpi-proxy -------------------------------
  # services.dpi-proxy.listen = "127.0.0.1";              # Address the proxy listens on. 127.0.0.1 is this machine's own programs only
  # services.dpi-proxy.method = [ "--tlsrec" "1+s" ];     # How byedpi gets the site name past the filter (its options). --tlsrec 1+s…
  # services.dpi-proxy.package = pkgs.byedpi;             # The byedpi package to use
  # services.dpi-proxy.port = 1080;                       # Port of the SOCKS5 proxy

  # ---- modules/system/services/snapcast --------------------------------
  # services.snapcast.awaySink = "matrix-voice";          # Name of the speakerless output that is the default while matrix voice…
  # services.snapcast.bufferMs = 1000;                    # End-to-end buffer, in milliseconds
  # services.snapcast.codec = "flac";                     # Audio codec on the network
  # services.snapcast.control.enable = true;              # Open the control port (JSON-RPC)
  # services.snapcast.control.port = 1705;                # Control port
  # services.snapcast.http.enable = false;                # Serve the Snapweb browser client and the HTTP JSON-RPC
  # services.snapcast.http.port = 1780;                   # HTTP port
  # services.snapcast.ignorePlayers = [ "mpd" ];          # Media players matrix voice pause leaves alone here, by their MPRIS name…
  # services.snapcast.interfaces = [ "tailscale0" ];      # Interfaces to open the ports on
  # services.snapcast.ip = "::";                          # Address to listen on, for the audio, control and HTTP ports alike
  # services.snapcast.latency = "100ms";                  # PipeWire capture latency for the source, as a pw-record time span
  # services.snapcast.localNetworks = [ ];                # Networks (NetworkManager connection names, as nmcli connection lists them)…
  # services.snapcast.pipe = "/run/snapcast/${stream}";   # The named pipe the source writes and snapserver reads
  # services.snapcast.port = 1704;                        # Audio port clients connect to
  # services.snapcast.sampleFormat = "48000:16:2";        # Audio format as rate:bits:channels, for capture and stream
  # services.snapcast.speaker.latency = 0;                # Milliseconds this machine's speakers lag behind, for snapclient to make up…
  # services.snapcast.speaker.output = "";                # The PipeWire output another machine's sound plays on here
  # services.snapcast.stream = "desktop";                 # Stream name, which is what a client shows in its stream list
  # services.snapcast.target = "";                        # A specific PipeWire node to capture
  # services.snapcast.user = …;                           # Whose sound is streamed: the machine's main user

  # ---- modules/system/services/test-vm ---------------------------------
  # services.test-vm.cores = 2;                           # Virtual CPU cores per guest
  # services.test-vm.diskSize = 65536;                    # Maximum size of each sparse guest disk in MiB
  # services.test-vm.maxGuests = 4;                       # Maximum running VMs on this host, including both network nodes
  # services.test-vm.memorySize = 4096;                   # Guest memory in MiB
  # services.test-vm.peers = { };                         # Other hosts that accept test reservations over SSH
  # services.test-vm.user = …;                            # Local user with root access to the test guests

  # ---- modules/server/agent --------------------------------------------
  # services.agent.apiKey = config.services.cliproxyapi.apiKey;  # Bearer key for endpoint: the key CLIProxyAPI's clients send
  # services.agent.endpoint = "http://127.0.0.1:${cliproxyapi port}/v1/chat/completions";  # OpenAI-style chat API the agent asks: this host's CLIProxyAPI
  # services.agent.historyTurns = 12;                     # Exchanges a conversation remembers
  # services.agent.httpTimeout = 600;                     # Seconds one model round may take (xhigh thinking takes a while)
  # services.agent.maxSteps = 16;                         # Most model rounds for one question
  # services.agent.maxTokens = 32000;                     # Longest answer of one model round, thinking included
  # services.agent.model = "claude-haiku-5-5(xhigh)";     # Model that answers and calls the tools
  # services.agent.prompt = "You are the user's home assistant. Now is {datetime}. Answer in the\nuser's language, briefly. Use the tools to find things out and to do\nthings; never say something is done unless a tool's answer says so.\n";  # The agent's system prompt; {datetime} is the time of each question.…

  # ---- modules/server/agent-tools --------------------------------------
  # services.agentTools.address = …;                      # Address the tool server listens on: this machine's Tailscale address
  # services.agentTools.github.column = null;             # Board column a new issue goes to when the user names none
  # services.agentTools.github.enable = true when `github.token` holds a token;  # Offer the GitHub tools, github_issues and github_cli (gh)
  # services.agentTools.github.owners = [ ];              # Accounts whose repositories are the user's; empty: the token's own account
  # services.agentTools.github.progress = "Waiting";      # Progress a new issue starts with, unless the user names another
  # services.agentTools.github.progressField = "Progress";  # The board field that says how far an issue is
  # services.agentTools.github.token = "";                # GitHub token the GitHub tools act with: a classic token with the repo and…
  # services.agentTools.port = 8012;                      # Port the tool server listens on
  # services.agentTools.searxngUrl = "";                  # A SearXNG to search with first, if you run one
  # services.agentTools.tools = { };                      # Switch single tools off (or back on) by name
  # services.agentTools.transcribe.token = <the voice service's token>;  # Access key for url, when it wants one
  # services.agentTools.transcribe.url = <the voice service's /v1/transcribe, when the host runs it>;  # Where voice messages and other recordings are turned into text
  # services.agentTools.vision.apiKey = config.services.cliproxyapi.apiKey;  # Key for the vision model's API (CLIProxyAPI's client key); empty: pictures…
  # services.agentTools.vision.model = "claude-haiku-5-5(low)";  # Model that reads pictures
  # services.agentTools.vision.url = "http://127.0.0.1:${cliproxyapi port}/v1";  # OpenAI-style API (base URL) of the model that reads pictures
  # services.agentTools.weatherLocation = "Istanbul";     # Where the weather is for when no place is named

  # ---- modules/server/anythingllm --------------------------------------
  # services.anythingllm.address = …;                     # This machine's Tailscale address, where other modules reach AnythingLLM's…
  # services.anythingllm.apiKey = "";                     # API key the other modules use to ask AnythingLLM questions
  # services.anythingllm.dataPath = "/var/lib/anythingllm";  # Folder where AnythingLLM keeps its data
  # services.anythingllm.image = "mintplexlabs/anythingllm:latest";  # Container image
  # services.anythingllm.jwtSecret = …;                   # Secret AnythingLLM signs its logins with (JWT_SECRET)
  # services.anythingllm.mcpServers = { };                # MCP tool servers AnythingLLM's @agent can use, by name
  #   each named entry has:
  #     tokenFile = null;                                 # File holding the bearer token, read when the list is written
  #     type = "streamable";                              # MCP transport: streamable HTTP (current) or SSE (older servers)
  #     url = …;                                          # Where the server answers, as AnythingLLM's container reaches it
  # services.anythingllm.openFirewall = true;             # Open port in the firewall
  # services.anythingllm.openrouterApiKey = "";           # OpenRouter API key, so workspaces can use models from openrouter.ai
  # services.anythingllm.port = 8010;                     # Host port AnythingLLM's web UI is published on
  # services.anythingllm.sigKey = …;                      # Passphrase AnythingLLM encrypts what it keeps with (SIG_KEY)
  # services.anythingllm.sigSalt = …;                     # Salt for that passphrase (SIG_SALT)
  # services.anythingllm.skillSelection = false;          # Let AnythingLLM pick which tools @agent sees for each question
  # services.anythingllm.user = …;                        # The user AnythingLLM's folders belong to, who may also use docker without…
  # services.anythingllm.workspaces = { };                # Workspaces to create and keep up to date, keyed by slug
  #   each named entry has:
  #     agentModel = null;                                # Which model runs @agent in this workspace (agentModel)
  #     agentProvider = null;                             # Which AI provider runs @agent in this workspace (agentProvider)
  #     chatMode = "chat";                                # How the workspace answers: "chat", "query" or "automatic"
  #     historyMessages = 0;                              # Earlier messages AnythingLLM adds to a request (openAiHistory)
  #     model = null;                                     # Which AI model answers in this workspace (its chatModel)
  #     prompt = "";                                      # The workspace's own system prompt (openAiPrompt)
  #     temperature = null;                               # How random the answers are (openAiTemp)

  # ---- modules/server/assistant ----------------------------------------
  # services.assistant.allowedSenders = [ "@${admin}:${serverName}" ];  # Full Matrix IDs whose messages are acted on
  # services.assistant.attachmentWait = 20;               # Seconds a photo or file waits for the message that comes with it
  # services.assistant.login = "assistant";               # Matrix user name the bot posts as (the part before the colon)
  # services.assistant.password = "";                     # Password of the bot's Matrix account (login)
  # services.assistant.prefix = "";                       # Only act on messages that start with this text
  # services.assistant.rooms = [ "assistant" ];           # Rooms to answer in, by name
  # services.assistant.user = …;                          # The user the assistant (and its reminders, reminders.nix) runs as, who…

  # ---- modules/server/assistant/reminders.nix --------------------------
  # services.assistant.reminders.calendars = [ config.services.nextcloud.agentTools.defaultCalendar ];  # Calendars whose events are reminded the evening before, by name
  # services.assistant.reminders.room = "Reminders";      # Name of the room the reminders are posted in
  # services.assistant.reminders.time = "21:00";          # When the next day's events are posted, as HH:MM on the evening before

  # ---- modules/server/cliproxyapi --------------------------------------
  # services.cliproxyapi.apiKey = "";                     # Key CLIProxyAPI's clients must send (Authorization: Bearer <key> or…
  # services.cliproxyapi.managementKey = "";              # Password of the web panel (/management.html), where the logins are made;…
  # services.cliproxyapi.selfCheck = true;                # Ask a model a sum through CLIProxyAPI after each change

  # ---- modules/server/deemix -------------------------------------------
  # services.deemix.dataPath = "/var/lib/deemix";         # Folder where Deemix keeps its settings (under config/)
  # services.deemix.image = "ghcr.io/bambanah/deemix:latest";  # Container image
  # services.deemix.musicPath = "/var/lib/deemix/downloads";  # Folder Deemix downloads music into
  # services.deemix.openFirewall = true;                  # Open port in the firewall
  # services.deemix.port = 8004;                          # Host port Deemix's web UI is published on
  # services.deemix.user = …;                             # The user Deemix's folders belong to, who may also use docker without sudo:…

  # ---- modules/server/focalboard ---------------------------------------
  # services.focalboard.dataPath = "/var/lib/focalboard";  # Folder where Focalboard keeps its data
  # services.focalboard.image = "mattermost/focalboard:latest";  # Container image
  # services.focalboard.openFirewall = true;              # Open port in the firewall
  # services.focalboard.port = 8007;                      # Host port Focalboard's web UI is published on
  # services.focalboard.user = …;                         # The user Focalboard's folders belong to, who may also use docker without…

  # ---- modules/server/freshrss -----------------------------------------
  # services.freshrss.address = …;                        # This machine's Tailscale address: nginx serves FreshRSS there, and it is…
  # services.freshrss.admin.password = …;                 # Password of that user
  # services.freshrss.admin.username = …;                 # Name of FreshRSS's first user, its admin
  # services.freshrss.dataPath = "/var/lib/freshrss";     # Folder where FreshRSS keeps its data
  # services.freshrss.owner = …;                          # The user FreshRSS's data folder belongs to: the machine's main user
  # services.freshrss.port = 8002;                        # Host port FreshRSS is served on

  # ---- modules/server/karakeep -----------------------------------------
  # services.karakeep.address = …;                        # This machine's Tailscale address, Karakeep's own address in its links…
  # services.karakeep.apiKey = "";                        # Karakeep API key, for what files into it: rss.nix and the Matrix link…
  # services.karakeep.chromeImage = "ghcr.io/karakeep-app/karakeep-chrome:release";  # Headless Chrome image used to fetch and save pages
  # services.karakeep.dataPath = "/var/lib/karakeep";     # Folder where Karakeep keeps its data
  # services.karakeep.image = "ghcr.io/karakeep-app/karakeep:release";  # Container image for the app
  # services.karakeep.meiliMasterKey = …;                 # Master key of the Meilisearch search index (MEILI_MASTER_KEY)
  # services.karakeep.meilisearchImage = "getmeili/meilisearch:v1.13.3";  # Image for the full-text search index
  # services.karakeep.nextauthSecret = …;                 # Secret Karakeep signs its logins with (NEXTAUTH_SECRET)
  # services.karakeep.openFirewall = true;                # Open port in the firewall
  # services.karakeep.port = 8005;                        # Host port Karakeep's web UI is published on
  # services.karakeep.user = …;                           # The user Karakeep's folders belong to, who may also use docker without…

  # ---- modules/server/karakeep/rss.nix ---------------------------------
  # services.karakeep.rss.apiKey = config.services.karakeep.apiKey;  # Karakeep API key: services.karakeep.apiKey unless set
  # services.karakeep.rss.feedGroups = { };               # Feed groups, by name: each a set of feed name to URL. lists picks the…
  # services.karakeep.rss.feeds = <the feeds of every list named in `lists`>;  # Feeds to follow, as name to URL
  # services.karakeep.rss.fileInto = "tag";               # Where a feed's entries go: tags, a list, or both
  # services.karakeep.rss.groupTags = true;               # Also tag each entry with the group its feed is in
  # services.karakeep.rss.httpTimeout = 60;               # Seconds to allow each Karakeep request
  # services.karakeep.rss.initialItems = 10;              # Newest entries to take from a feed the first time it is seen
  # services.karakeep.rss.intervalSeconds = 900;          # Seconds to wait between passes over every feed
  # services.karakeep.rss.karakeepUrl = "http://127.0.0.1:${karakeep.port}";  # Base URL of the Karakeep instance to file into
  # services.karakeep.rss.listPrefix = "rss: ";           # Text put before a feed's name to make its list name
  # services.karakeep.rss.lists = [ ];                    # Feed groups from feedGroups to follow, by name
  # services.karakeep.rss.migrateLists = false;           # Tag the bookmarks in the old per-feed lists, once
  # services.karakeep.rss.tagPrefix = "rss: ";            # Text put before a feed's (or group's) name to make its tag

  # ---- modules/server/kdeconnect ---------------------------------------
  # services.kdeconnect.autoPair.enable = true;           # Pair with every allowed phone and tablet without a screen to accept on
  # services.kdeconnect.autoPair.networks = [ "100.64.0.0/10" "fd7a:115c:a1e0::/48" ];  # Networks a phone must be linked from to be paired automatically
  # services.kdeconnect.autoPair.plugins = [ "kdeconnect_sms" "kdeconnect_ping" "kdeconnect_battery" "kdeconnect_connectivity_report" ];  # The only plugins left on for a phone paired automatically
  # services.kdeconnect.autoPair.requestEveryHours = 24;  # How often to ask a phone in reach that is not paired, in hours
  # services.kdeconnect.autoPair.types = [ "phone" "tablet" ];  # KDE Connect device types that are paired
  # services.kdeconnect.customDevices = …;                # Addresses to contact directly instead of waiting to find them: the phones'…
  # services.kdeconnect.dataPath = "/var/lib/kdeconnect";  # Folder for this daemon's config, data and cache
  # services.kdeconnect.deviceName = config.networking.hostName;  # Name shown for this machine in the phone's device list
  # services.kdeconnect.identity = null;                  # This machine's KDE Connect identity and paired devices
  # services.kdeconnect.openFirewall = true;              # Open the KDE Connect port range (1714-1764, TCP and UDP)
  # services.kdeconnect.package = pkgs.kdePackages.kdeconnect-kde;  # KDE Connect package providing kdeconnectd
  # services.kdeconnect.reconnectSeconds = 20;            # How often to check that the phones are linked, in seconds
  # services.kdeconnect.user = …;                         # The user KDE Connect runs as, who also owns its folders: the machine's…

  # ---- modules/server/mailserver ---------------------------------------
  # services.mailserver.accounts = { };                   # Every mailbox: its address (also the login) and password hash
  #   each named entry has:
  #     aliases = [ ];                                    # More addresses delivered to this one, which it may also send as
  #     hashedPassword = …;                               # The password's hash, never the password: mkpasswd -s (yescrypt)
  #     quota = null;                                     # How much mail this address may keep; null is no limit
  #     sendOnly = false;                                 # Only sends: mail to it is refused (a noreply@ address)
  # services.mailserver.acme = <true, unless a domain or hostName is a placeholder (example.com, .test, …)>;  # Get the certificate from Let's Encrypt (HTTP-01 on port 80)
  # services.mailserver.aliases = { };                    # Addresses delivered to one or more of the accounts, which may send as…
  # services.mailserver.autoconfig = true;                # Answer the mail apps' setup question at autoconfig.<domain>
  # services.mailserver.domains = [ ];                    # The domains this machine takes mail for
  # services.mailserver.forwards = { };                   # Addresses whose mail is passed on, to any address (here or elsewhere)
  # services.mailserver.hostName = "mail.<first domain>";  # The server's own name: how it greets other mail servers
  # services.mailserver.publicInterface = null;           # The network card that faces the internet
  # services.mailserver.relayDomains = { };               # Domains whose mail another program here takes, not a mailbox
  #   each named entry has:
  #     mx = "mail.<the mail domain it is under>", else hostName;  # The name its MX record points at
  #     transport = …;                                    # Where Postfix hands the domain's mail (transport(5)): a program on this…
  #     web = false;                                      # The domain is a web page here too. mail-dns then lists its A record
  # services.mailserver.webmail = true;                   # Roundcube, the webmail, at https://<hostName>

  # ---- modules/server/metabase -----------------------------------------
  # services.metabase.dataPath = "/var/lib/metabase";     # Folder mounted into the Metabase container as /data
  # services.metabase.image = "metabase/metabase:latest";  # Container image
  # services.metabase.port = 8015;                        # Host port Metabase's web UI is published on
  # services.metabase.user = …;                           # The user Metabase's folders belong to, who may also use docker without…

  # ---- modules/server/music-gateway ------------------------------------
  # services.music-gateway.httpsPort = 4534;              # Tailscale Serve HTTPS port for OpenSubsonic clients
  # services.music-gateway.library = "/mnt/local-storage-ssd/Musics";  # Music directory immediately below a dedicated mount with Artists and…
  # services.music-gateway.requestUsers = [ ];            # Navidrome logins allowed to search MusicBrainz and request missing tracks
  # services.music-gateway.user = …;                      # Library owner who runs the isolated Storage Manager worker

  # ---- modules/server/n8n ----------------------------------------------
  # services.n8n.address = …;                             # This machine's Tailscale address: n8n and its nginx proxy listen there
  # services.n8n.admin.password = …;                      # Password of n8n's login (basic auth)
  # services.n8n.admin.username = …;                      # User name of n8n's login (basic auth)
  # services.n8n.port = 8003;                             # Host port the n8n nginx proxy listens on

  # ---- modules/server/netdata ------------------------------------------
  # services.netdata.dataPath = "/var/lib/netdata";       # Folder where Netdata keeps its data
  # services.netdata.image = "netdata/netdata:v2.11.0";   # Container image
  # services.netdata.openFirewall = true;                 # Open port in the firewall
  # services.netdata.owner = …;                           # The user Netdata's folders belong to, who may also use docker without…
  # services.netdata.port = 19999;                        # Port of the Netdata dashboard, for the firewall rule

  # ---- modules/server/nextcloud ----------------------------------------
  # services.nextcloud.address = …;                       # This machine's Tailscale address: a name Nextcloud may be reached by, and…
  # services.nextcloud.admin.password = …;                # Password of the admin account
  # services.nextcloud.admin.username = …;                # Name of the admin account, made on first install
  # services.nextcloud.dataPath = "/var/lib/nextcloud";   # Folder for Nextcloud's own state
  # services.nextcloud.database.name = …;                 # Name of Nextcloud's Postgres database
  # services.nextcloud.database.password = …;             # Password of that database user
  # services.nextcloud.database.user = …;                 # User Nextcloud logs in to its Postgres database as
  # services.nextcloud.domains = [ ];                     # Extra host names Nextcloud may be reached at
  # services.nextcloud.image = "nextcloud:32-apache";     # Container image, shared by the app and cron containers
  # services.nextcloud.openFirewall = true;               # Open port in the firewall
  # services.nextcloud.port = 8012;                       # Host port Nextcloud is published on
  # services.nextcloud.postgresImage = "postgres:16-alpine";  # Image for the database container
  # services.nextcloud.redisImage = "redis:7-alpine";     # Image for the cache and file-locking container
  # services.nextcloud.user = …;                          # The user Nextcloud's folders belong to, who may also use docker without…
  # services.nextcloud.users = { };                       # Nextcloud accounts to set up, keyed by Nextcloud user ID
  #   each named entry has:
  #     isAdmin = false;                                  # Add this user to the admin group when the account is created
  #     password = null;                                  # Password to create this account with
  #     storageExclude = [ ];                             # Paths inside this user's files to hide from Nextcloud
  #     storageMounts = { };                              # Host folders to show inside this user's files, as name -> path
  #     storageRoot = null;                               # Host folder shown as this user's whole Nextcloud files area

  # ---- modules/server/nextcloud/agent-tools.nix ------------------------
  # services.nextcloud.agentTools.account = "admin";      # Nextcloud user the tools act as
  # services.nextcloud.agentTools.defaultCalendar = "Reminders";  # Calendar a new event goes to when the user names none
  # services.nextcloud.agentTools.defaultTaskList = "Main";  # Task list a new task goes to when the user names none
  # services.nextcloud.agentTools.password = "";          # Password the tools log in to Nextcloud with: account's, or an app password…
  # services.nextcloud.agentTools.shellTasksUser = null;  # Local user allowed to forward the private task socket to OpenShell
  # services.nextcloud.agentTools.tools.calendar = true;  # Offer the calendar tool
  # services.nextcloud.agentTools.tools.cloud_api = true;  # Offer the cloud_api tool
  # services.nextcloud.agentTools.tools.cloud_files = true;  # Offer the cloud_files tool
  # services.nextcloud.agentTools.tools.cloud_search = true;  # Offer the cloud_search tool
  # services.nextcloud.agentTools.tools.contacts = true;  # Offer the contacts tool
  # services.nextcloud.agentTools.tools.tasks = true;     # Offer the tasks tool
  # services.nextcloud.agentTools.url = "http://${config.services.nextcloud.address}:${config.services.nextcloud.port}";  # Root URL of the Nextcloud to act on (no /remote.php)
  # services.nextcloud.agentTools.username = config.services.nextcloud.agentTools.account;  # Name the tools log in to Nextcloud with; account when not set

  # ---- modules/server/nocodb -------------------------------------------
  # services.nocodb.address = …;                          # This machine's Tailscale address, NocoDB's own address in its links…
  # services.nocodb.admin.email = …;                      # Address of NocoDB's super-admin, its login
  # services.nocodb.admin.password = …;                   # Password of the super-admin: 8 characters at least, with an uppercase…
  # services.nocodb.authJwtSecret = …;                    # Secret NocoDB signs its logins with (NC_AUTH_JWT_SECRET)
  # services.nocodb.dataPath = "/var/lib/nocodb";         # Folder where NocoDB keeps its data
  # services.nocodb.database.name = …;                    # Name of NocoDB's Postgres database (its metadata)
  # services.nocodb.database.password = …;                # Password of that database user; URL-safe, as it goes into NC_DB as it is
  # services.nocodb.database.user = …;                    # User NocoDB logs in to its Postgres database as
  # services.nocodb.image = "nocodb/nocodb:2026.08.1";    # Container image, shared by the app and the worker
  # services.nocodb.openFirewall = true;                  # Open port in the firewall
  # services.nocodb.port = 8013;                          # Host port NocoDB's web UI is published on
  # services.nocodb.postgresImage = "postgres:17-alpine";  # Image for the metadata database container
  # services.nocodb.redisImage = "redis:7-alpine";        # Image for the cache container
  # services.nocodb.user = …;                             # The user NocoDB's folders belong to, who may also use docker without sudo:…

  # ---- modules/server/ntfy ---------------------------------------------
  # services.ntfy.baseUrl = …;                            # Address the phone uses to reach this ntfy
  # services.ntfy.behindProxy = config.services.ntfy.tailscaleServe;  # Trust the client address a proxy passes on (X-Forwarded-For)
  # services.ntfy.dataPath = "/var/lib/ntfy";             # Folder where ntfy keeps its data: the message cache and attachments
  # services.ntfy.image = "binwiederhier/ntfy:v2.28.0";   # Container image
  # services.ntfy.openFirewall = true;                    # Open port in the firewall
  # services.ntfy.port = 8018;                            # Host port ntfy's web UI is published on
  # services.ntfy.tailscaleServe = false;                 # Publish ntfy over HTTPS on the tailnet with tailscale serve
  # services.ntfy.tailscaleServePort = 8443;              # HTTPS port for tailscale serve
  # services.ntfy.user = …;                               # The user ntfy's folders belong to, who may also use docker without sudo:…

  # ---- modules/server/ollama -------------------------------------------
  # services.ollama.maxLoadedModels = 1;                  # How many models may sit in memory at once
  # services.ollama.openOnDocker = true;                  # Open the port on the docker0 bridge, so containers can reach it
  # services.ollama.parallel = 1;                         # How many requests one model answers at the same time

  # ---- modules/server/openshell ----------------------------------------
  # services.openshell.address = …;                       # This machine's Tailscale address, which the gateway's certificate names
  # services.openshell.allowDriverConfig = false;         # Let a sandbox mount a Docker volume (sandbox create --driver-config-json)
  # services.openshell.claudePackage = pkgs-unstable.claude-code;  # Claude Code in the sandbox image
  # services.openshell.codexModel = "gpt-6.3-astra";      # The model Codex starts with in a sandbox: one CLIProxyAPI lists. codex -m…
  # services.openshell.codexPackage = pkgs-unstable.codex;  # Codex in the sandbox image
  # services.openshell.dataPath = "/var/lib/openshell";   # Folder where the gateway keeps its state, readable by root only.…
  # services.openshell.dnsName = …;                       # This machine's MagicDNS name, which the gateway's certificate names
  # services.openshell.port = 8016;                       # Port the gateway answers on; openshell connects here
  # services.openshell.sandboxPackages = [ … ];           # Programs in the sandbox image besides Claude Code and Codex
  # services.openshell.selfCheck = true;                  # Check Claude Code and Codex in the background after gateway setup
  # services.openshell.shells = [ ];                      # Independent sandboxes to start on this machine at boot
  #   each entry has:
  #     agentInstructions = "";                           # Additional instructions for Codex and Claude in this shell's managed homes
  #     command = [ ];                                    # Long-running program and arguments
  #     environment = { };                                # Literal, non-secret variables supplied to OpenShell
  #     name = …;                                         # Unique sandbox name, up to 19 lowercase letters, digits and single hyphens
  #     network = false;                                  # Turn on access to the host's HTTP and SOCKS proxy
  #     packages = [ ];                                   # Extra programs with their supported settings and OpenShell sign-ins
  #     paths = [ ];                                      # Host files and directories to share with this sandbox
  #       paths.optional = false;                         # Skip this share if its source is missing at startup
  #       paths.readOnly = true;                          # Prevent writes to the host path
  #       paths.source = …;                               # Existing host path, absolute or starting with ~/ for the OpenShell user
  #       paths.target = …;                               # Location of this share below /sandbox
  #     providers = [ ];                                  # Additional OpenShell providers to attach by name
  #     readOnlySkills = false;                           # Mount all skills (true) or the listed skills read-only from the Nix store
  #     skills = [ ];                                     # Skill directories to share for editing with other shells on this machine
  # services.openshell.sshClipboardClients = { };         # Wayland desktops for pasting images over SSH in Matrix and project shells
  # services.openshell.user = …;                          # The main user, who gets the gateway's client certificate

  # ---- modules/server/oracle -------------------------------------------
  # services.oracle.apiKey = config.services.cliproxyapi.apiKey;  # API key sent to endpoint
  # services.oracle.endpoint = "http://127.0.0.1:${cliproxyapi port}/v1/chat/completions";  # Full URL of the OpenAI-style chat API that writes the reports
  # services.oracle.httpTimeout = 3600;                   # Seconds to wait for a model to answer
  # services.oracle.login = "oracle";                     # Matrix user name the bot posts as (the part before the colon)
  # services.oracle.maxInputChars = 60000;                # Most characters of a command's output passed to the model
  # services.oracle.model = "claude-haiku-5-5";           # Model for tasks that name none
  # services.oracle.password = "";                        # Password of the bot's Matrix account (login)
  # services.oracle.separator = "────────────────────";   # Written between a report's title and its body
  # services.oracle.tasks = [ ];                          # Reports to make, each on its own schedule
  #   each entry has:
  #     command = …;                                      # Shell command whose output the model is shown
  #     commandTimeout = 120;                             # Seconds the collecting command may take
  #     enable = true;                                    # Run this task
  #     interval = "";                                    # How often to run, as a systemd time span: "1d", "1M", "12h"
  #     keep = "tail";                                    # Which end of long output to keep: "head" or "tail"
  #     maxInputChars = null;                             # Output limit for this task; null uses the top-level one
  #     model = null;                                     # Model for this task, or null for the default
  #     name = …;                                         # Short name, unique across tasks
  #     onCalendar = "";                                  # When to run, as a systemd calendar time
  #     packages = [ ];                                   # Extra packages on this task's PATH
  #     prompt = …;                                       # What to ask about the output
  #     room = …;                                         # Name of the room to report into
  #     title = "";                                       # Heading put above the answer
  # services.oracle.user = …;                             # The user the oracle runs as, who also owns its folders: the machine's main…

  # ---- modules/server/planner ------------------------------------------
  # services.planner.calendar = "Main";                   # Nextcloud calendar for scheduled events
  # services.planner.intervalSeconds = 60;                # Seconds between checks for changes to Nextcloud tasks
  # services.planner.linkRooms = [ ];                     # Matrix room IDs whose messages and link previews the planner reads
  # services.planner.personalList = "Main";               # Nextcloud list for exams, assignments and personal tasks
  # services.planner.projectList = "Project";             # Nextcloud list for project tasks
  # services.planner.projectTags = [ ];                   # Additional project names to use as tags
  # services.planner.projectsFolder = null;               # Nextcloud folder whose immediate directory names supply project tags

  # ---- modules/server/rsshub -------------------------------------------
  # services.rsshub.browser = false;                      # Use the image with a Chromium browser inside
  # services.rsshub.cacheSeconds = 600;                   # How long a fetched feed is kept and served again, in seconds
  # services.rsshub.environment = { };                    # More settings for RSSHub, as environment variables
  # services.rsshub.image = "diygod/rsshub:2026-10-07" (with "chromium-bundled-" before the date when browser is on);  # Container image, pinned to a dated build
  # services.rsshub.port = 8014;                          # Port RSSHub answers on
  # services.rsshub.user = …;                             # The user who may use docker without sudo, to manage RSSHub's container:…

  # ---- modules/server/simplelogin --------------------------------------
  # services.simplelogin.adminEmail = <the first address in `users`>;  # Where SimpleLogin's own warnings go
  # services.simplelogin.domain = null;                   # The alias domain, also the web page's name
  # services.simplelogin.image = <from secrets>;          # SimpleLogin's image, pinned by digest
  # services.simplelogin.users = { };                     # The accounts, by address (its mailbox, also its login), each with its…

  # ---- modules/server/social -------------------------------------------
  # services.social.accountsFile = …;                     # Private JSON file with the Nextcloud, mail, GitHub, GitLab and other accounts
  # services.social.interval = 60;                        # Seconds between checks
  # services.social.listName = "response";                # Nextcloud task list to create or reuse
  # services.social.mailboxes = [ ];                      # Mailboxes to follow, each by alias, address or the part before the @
  # services.social.matrixSessionFile = null;             # Matrix session file, to notice mail replies sent from Postmoogle rooms
  # services.social.skipAutomaticMail = true;             # Leave out newsletters, receipts and other mail sent by programs

  # ---- modules/server/stemdeck -----------------------------------------
  # services.stemdeck.cachePath = "/var/cache/stemdeck";  # Folder for the Demucs model files (about 170 MB)
  # services.stemdeck.dataPath = "/var/lib/stemdeck";     # Folder for the library: each job's song and its stems
  # services.stemdeck.device = "auto";                    # Which processor Demucs runs on
  # services.stemdeck.image = "ghcr.io/stemdeckapp/stemdeck:0.17.2";  # Container image, pinned to a release
  # services.stemdeck.jobTtlSeconds = 0;                  # How long finished jobs stay on disk, in seconds
  # services.stemdeck.maxDurationSec = 1200;              # Longest track accepted, in seconds
  # services.stemdeck.maxPendingJobs = 3;                 # How many jobs may wait before new ones are refused with a 503
  # services.stemdeck.model = "htdemucs_6s";              # Demucs model
  # services.stemdeck.openFirewall = true;                # Open port in the firewall
  # services.stemdeck.port = 8011;                        # Host port stemdeck's web UI is published on
  # services.stemdeck.tailscaleServe = false;             # Publish over HTTPS on the tailnet with tailscale serve
  # services.stemdeck.tailscaleServePort = 10000;         # HTTPS port for tailscale serve
  # services.stemdeck.useGpu = false;                     # Give the container the NVIDIA GPU
  # services.stemdeck.user = …;                           # The user StemDeck's folders belong to, who may also use docker without…

  # ---- modules/server/superproductivity --------------------------------
  # services.superproductivity.dataPath = "/var/lib/superproductivity";  # Folder mounted into the Super Productivity container as /data
  # services.superproductivity.image = "johannesjo/super-productivity:latest";  # Container image
  # services.superproductivity.openFirewall = true;       # Open port in the firewall
  # services.superproductivity.port = 8018;               # Host port Super Productivity's web UI is published on
  # services.superproductivity.user = …;                  # The user Super Productivity's folders belong to, who may also use docker…

  # ---- modules/server/synapse ------------------------------------------
  # services.synapse.address = …;                         # This machine's Tailscale address: Synapse and the bridges reach each other…
  # services.synapse.admin.password = …;                  # Password of Synapse's admin account
  # services.synapse.admin.username = …;                  # User name of Synapse's admin account, without the @ or :server part
  # services.synapse.containerDns = [ "8.8.8.8" "9.9.9.9" ];  # DNS servers for Synapse and its bridge containers
  # services.synapse.containerHttpsAddress = "172.17.0.1";  # Address where containers reach Synapse's HTTPS (tailscaleServe) by its…
  # services.synapse.dataPath = "/var/lib/synapse";       # Folder where Synapse keeps its data
  # services.synapse.database.name = …;                   # Name of Synapse's Postgres database
  # services.synapse.database.password = …;               # Password of that database user
  # services.synapse.database.user = …;                   # User Synapse logs in to its Postgres database as
  # services.synapse.dnsName = …;                         # This machine's MagicDNS name: a publicBaseUrl on it is mapped inside every…
  # services.synapse.extraUsers = [ ];                    # Extra accounts to create on first start, for bots on other machines
  #   each entry has:
  #     login = …;                                        # User name of the account, without the @ or :server part
  #     password = …;                                     # Its password, from the vault
  # services.synapse.formSecret = …;                      # Key Synapse signs the values of its web forms with (form_secret)
  # services.synapse.image = "matrixdotorg/synapse:v1.159.0";  # Synapse container image, pinned
  # services.synapse.ipRangeWhitelist = <the tailnet plus the Docker bridge address for a shared ntfy gateway>;  # Private address ranges Synapse may still connect to
  # services.synapse.macaroonSecretKey = …;               # Key Synapse signs its tokens with (macaroon_secret_key)
  # services.synapse.openFirewall = true;                 # Open port in the firewall
  # services.synapse.port = 8008;                         # Host port for Synapse's client and federation API
  # services.synapse.postgresImage = "postgres:16-alpine";  # Image for the Synapse database container
  # services.synapse.publicBaseUrl = "http://${address}:${port}";  # The URL clients connect to (point Element here)
  # services.synapse.registrationSharedSecret = …;        # Shared secret that lets register_new_matrix_user make accounts
  # services.synapse.serverName = "";                     # Server name: the part after the colon in @user:example.com
  # services.synapse.tailscaleServe = false;              # Serve Synapse over HTTPS on the tailnet with tailscale serve
  # services.synapse.user = …;                            # The user Synapse's folders belong to, who may also use docker without…

  # ---- modules/server/synapse/agent-tools.nix --------------------------
  # services.synapse.agentTools.autoJoin = [ the assistant musicBot ];  # Bots whose invitations the user's account accepts, as Matrix IDs or logins
  # services.synapse.agentTools.feedKinds = [ "github" "rss" "logs" "ai-models" ];  # Kinds of rooms that are feeds, not people
  # services.synapse.agentTools.kinds = <one pattern per bridge, from its login and userPrefix options>;  # Which bridge a room belongs to, as a pattern on its users' IDs
  # services.synapse.agentTools.musicBot = null;          # The music room bot (storage-manager's music.room), as a login or Matrix ID
  # services.synapse.agentTools.ownBots = <the assistant, musicBot, the log room's bot and the room analyzer>;  # This server's own bots, as Matrix IDs or logins
  # services.synapse.agentTools.tools.chat_file = true;   # Offer the chat_file tool
  # services.synapse.agentTools.tools.chat_mark_read = true;  # Offer the chat_mark_read tool
  # services.synapse.agentTools.tools.chat_messages = true;  # Offer the chat_messages tool
  # services.synapse.agentTools.tools.chat_rooms = true;  # Offer the chat_rooms tool
  # services.synapse.agentTools.tools.chat_send = true;   # Offer the chat_send tool
  # services.synapse.agentTools.tools.email_send = true;  # Offer the email_send tool
  # services.synapse.agentTools.tools.music = true;       # Offer the music tool

  # ---- modules/server/synapse/artificial-analysis.nix ------------------
  # services.synapse.bridges.artificialAnalysis.apiKey = "";  # Artificial Analysis API key: a free one from…
  # services.synapse.bridges.artificialAnalysis.displayName = "AI models";  # Name the bridge's user shows in the room
  # services.synapse.bridges.artificialAnalysis.followDays = 7;  # Days a message is kept up to date as Artificial Analysis fills in numbers
  # services.synapse.bridges.artificialAnalysis.initialModels = 3;  # How many of the newest language models to post on the very first check
  # services.synapse.bridges.artificialAnalysis.intervalSeconds = 10800;  # Seconds between checks of the language model list
  # services.synapse.bridges.artificialAnalysis.login = "aimodels";  # Matrix user name the bridge logs in as
  # services.synapse.bridges.artificialAnalysis.media = [ ];  # Other kinds of models to post too, with their arena scores
  # services.synapse.bridges.artificialAnalysis.mediaIntervalSeconds = 86400;  # Seconds between checks of each media list
  # services.synapse.bridges.artificialAnalysis.owners = [ the admin user ];  # Matrix users invited to the room, as admins
  # services.synapse.bridges.artificialAnalysis.password = "";  # Password of the bridge's Matrix user (login)
  # services.synapse.bridges.artificialAnalysis.roomName = "AI models";  # Name of the room the models are posted in
  # services.synapse.bridges.artificialAnalysis.scoreWaitHours = 72;  # Hours a new language model with no Intelligence score waits for one

  # ---- modules/server/synapse/discord.nix ------------------------------
  # services.synapse.bridges.discord.image = "dock.mau.dev/mautrix/discord:v0.7.7";  # Container image, from mautrix's own registry (dock.mau.dev)
  # services.synapse.bridges.discord.proxy = <services.dpi-proxy.url when the dpi-proxy module is imported, else null>;  # Proxy for every connection the bridge makes to Discord

  # ---- modules/server/synapse/github.nix -------------------------------
  # services.synapse.bridges.github.avatars = true;       # Give each repository's user the owner's GitHub picture
  # services.synapse.bridges.github.defaults = { };       # What a repository watches when it does not say
  #   each named entry has:
  #     comments = false;                                 # Post comments on issues and pull requests
  #     commits = false;                                  # Post new commits: true for the default branch, or a branch name
  #     issues = false;                                   # Post new issues
  #     merges = false;                                   # Post merged pull requests
  #     pulls = false;                                    # Post new pull requests
  #     releases = true;                                  # Post new releases
  #     reviews = false;                                  # Post comments on the code of pull requests
  #     stars = false;                                    # Post new stars
  #     tags = false;                                     # Post new tags
  # services.synapse.bridges.github.fetchTimeout = 30;    # Seconds to wait for one answer from GitHub
  # services.synapse.bridges.github.follow = [ ];         # Single pull requests, merge requests and issues to follow closely, as links
  # services.synapse.bridges.github.gitlab.defaults = { };  # What a GitLab project watches when it does not say
  #   each named entry has:
  #     branchPipelines = false;                          # Post the pipelines of the default branch (true) or of the branch named
  #     comments = true;                                  # Post comments on the watched merge requests (and issues)
  #     issues = false;                                   # Post issues opened, closed and reopened
  #     mergeRequests = true;                             # Post merge requests opened, marked ready, merged, closed and reopened
  #     pipelines = true;                                 # Post when a pipeline of an open merge request passes, fails or is canceled
  # services.synapse.bridges.github.gitlab.host = "gitlab.com";  # GitLab instance a project without a link of its own is on
  # services.synapse.bridges.github.gitlab.projects = [ ];  # GitLab projects to watch, each posting as its own Matrix user
  #   each entry has:
  #     author = null;                                    # Only the merge requests (and issues) this GitLab user opened
  #     branchPipelines = null;                           # Post the pipelines of the default branch (true) or of the branch named
  #     comments = null;                                  # Post comments on the watched merge requests (and issues)
  #     issues = null;                                    # Post issues opened, closed and reopened
  #     mergeRequests = null;                             # Post merge requests opened, marked ready, merged, closed and reopened
  #     name = null;                                      # Name its Matrix user shows, instead of the project's last path part
  #     pipelines = null;                                 # Post when a pipeline of an open merge request passes, fails or is canceled
  #     project = …;                                      # The project, as group/project (or group/sub/project) or a link to it
  # services.synapse.bridges.github.gitlab.token = "";    # GitLab token, or ""
  # services.synapse.bridges.github.gitlab.userPrefix = "gitlab_";  # Start of every GitLab project's Matrix user name
  # services.synapse.bridges.github.initialItems = 1;     # How many existing items to post for a newly switched-on item
  # services.synapse.bridges.github.intervalSeconds = 900;  # How often each switched-on item is checked, in seconds
  # services.synapse.bridges.github.issueCommentOwners = [ ];  # GitHub accounts whose watched repositories also post issue comments
  # services.synapse.bridges.github.links = [ ];          # Old format: one GitHub page link per thing watched
  #   each entry has:
  #     url = …;                                          # Address of the GitHub page to watch
  # services.synapse.bridges.github.login = "github";     # Matrix user name of the bot that makes the room
  # services.synapse.bridges.github.owners = [ ];         # Matrix users invited to the room, as admins
  # services.synapse.bridges.github.password = "";        # Seed of the appservice's two tokens: a long random text
  # services.synapse.bridges.github.repos = [ ];          # GitHub repositories to watch, each posting as its own Matrix user
  #   each entry has:
  #     comments = null;                                  # Post new comments on issues and pull requests
  #     commits = null;                                   # Post new commits: true for the default branch, or a branch name
  #     issues = null;                                    # Post new issues (and their closes and reopens)
  #     merges = null;                                    # Post new merged pull requests only (pulls already includes them)
  #     name = null;                                      # Name its Matrix user shows, instead of the repository name
  #     pulls = null;                                     # Post new pull requests (and their merges and closes)
  #     releases = null;                                  # Post new releases
  #     repo = …;                                         # The repository, as owner/repo or https://github.com/owner/repo
  #     reviews = null;                                   # Post new comments on the code of pull requests
  #     stars = null;                                     # Post new stars: who gave one, or round numbers on a popular repository
  #     tags = null;                                      # Post new tags
  # services.synapse.bridges.github.room = "GitHub";      # Name of the one room every repository posts in
  # services.synapse.bridges.github.token = "";           # GitHub token for its API, or ""
  # services.synapse.bridges.github.userAgent = "matrix-github-bridge";  # User-Agent sent to GitHub
  # services.synapse.bridges.github.userPrefix = "github_";  # Start of every repository user's name

  # ---- modules/server/synapse/gmessages.nix ----------------------------
  # services.synapse.bridges.gmessages.image = "dock.mau.dev/mautrix/gmessages:v26.08";  # Container image, from mautrix's own registry (dock.mau.dev)

  # ---- modules/server/synapse/karakeep-links.nix -----------------------
  # services.synapse.karakeepLinks.apiKey = config.services.karakeep.apiKey;  # Karakeep API key: Karakeep's own (services.karakeep.apiKey) by default
  # services.synapse.karakeepLinks.batchSize = 200;       # Events to read per query
  # services.synapse.karakeepLinks.fileInto = "tag";      # Where a room's links go: a tag, a list, or both
  # services.synapse.karakeepLinks.httpTimeout = 60;      # Seconds to allow each Karakeep request
  # services.synapse.karakeepLinks.intervalSeconds = 60;  # How long to wait once caught up
  # services.synapse.karakeepLinks.karakeepUrl = "http://127.0.0.1:${karakeep.port}";  # Base URL of the Karakeep instance to file into
  # services.synapse.karakeepLinks.listPrefix = "room: ";  # Put before the room's name to make its list name
  # services.synapse.karakeepLinks.migrateLists = false;  # Tag the bookmarks in the old per-room lists, once
  # services.synapse.karakeepLinks.nextcloudUrl = null;   # Save private Nextcloud links to room attachments
  # services.synapse.karakeepLinks.rooms = [ ];           # Rooms to collect from; empty means every room
  # services.synapse.karakeepLinks.tagPrefix = "room: ";  # Put before the room's name to make its tag

  # ---- modules/server/synapse/linkedin.nix -----------------------------
  # services.synapse.bridges.linkedin.image = "dock.mau.dev/mautrix/linkedin:v26.09";  # Container image, from mautrix's own registry (dock.mau.dev)

  # ---- modules/server/synapse/logs.nix ---------------------------------
  # services.synapse.bridges.logs.bind = "0.0.0.0";       # Address to listen on
  # services.synapse.bridges.logs.login = "logbot";       # Matrix user name the service posts as
  # services.synapse.bridges.logs.maxBodyBytes = 1048576;  # Largest request accepted, in bytes
  # services.synapse.bridges.logs.maxMessageChars = 16000;  # Longest log line, in characters
  # services.synapse.bridges.logs.msgtype = "m.notice";   # Matrix message type for log lines
  # services.synapse.bridges.logs.openFirewall = true;    # Open port in the firewall
  # services.synapse.bridges.logs.owners = [ the admin user ];  # Matrix users invited to each log room, as admins
  # services.synapse.bridges.logs.password = "";          # Password of the service's Matrix user (login), made with it on first start
  # services.synapse.bridges.logs.port = 8010;            # Port the HTTP endpoint listens on
  # services.synapse.bridges.logs.roomPrefix = "Log: ";   # Text in front of every room name
  # services.synapse.bridges.logs.token = "";             # Bearer token a program sends with each log line

  # ---- modules/server/synapse/mail-fetch.nix ---------------------------
  # services.synapse.bridges.postmoogle.fetch.accounts = { };  # Mail accounts this host pulls, each under a short name
  #   each named entry has:
  #     address = …;                                      # The account's full email address
  #     domain = <the domain part of `address`>;          # Domain part of the Postmoogle address
  #     folders = [ "INBOX" ];                            # IMAP folders to pull from this account
  #     imap = …;                                         # Where to pull this account's mail from
  #       imap.host = …;                                  # Server to connect to
  #       imap.password = …;                              # Password for this server
  #       imap.port = 993;                                # Port to connect to
  #       imap.ssl = true;                                # Encrypt the connection
  #       imap.username = <the account's address>;        # Login name
  #     mailbox = <the local part of `address`>;          # Postmoogle mailbox that gets this account's mail
  #     smtp = null;                                      # Outgoing mail server for replies from this account's room
  #       smtp.host = …;                                  # Server to connect to
  #       smtp.password = …;                              # Password for this server
  #       smtp.port = 587;                                # Port to connect to
  #       smtp.starttls = true;                           # Encrypt the connection
  #       smtp.username = <the account's address>;        # Login name
  # services.synapse.bridges.postmoogle.fetch.archive = null;  # Folder that keeps every fetched message as a real mail file
  # services.synapse.bridges.postmoogle.fetch.cleanup.dryRun = false;  # Only log what would be moved; move nothing
  # services.synapse.bridges.postmoogle.fetch.cleanup.enable = false;  # Turn on moving junk mail to Trash each night (needs archive)
  # services.synapse.bridges.postmoogle.fetch.cleanup.onCalendar = "*-*-* 03:30:00";  # When the nightly run starts, as a systemd calendar time
  # services.synapse.bridges.postmoogle.fetch.cleanup.rules = [ ];  # What counts as junk, first match wins
  #   each entry has:
  #     accounts = [ ];                                   # Account names it applies to (as in accounts)
  #     enable = true;                                    # false keeps the rule written down but unused
  #     from = null;                                      # Regular expression for the sender, any case
  #     keepDays = …;                                     # Days a matching mail stays in the mailbox before it goes to Trash
  #     name = …;                                         # What the rule is for, as it shows in the log
  #     subject = null;                                   # Regular expression for the subject, any case
  # services.synapse.bridges.postmoogle.fetch.delayMs = 250;  # Pause between messages, in milliseconds
  # services.synapse.bridges.postmoogle.fetch.idle = true;  # Wait for new mail instead of polling for it
  # services.synapse.bridges.postmoogle.fetch.interval = "5min";  # How often to poll, as a systemd time span
  # services.synapse.bridges.postmoogle.fetch.maxMessageBytes = 26214400;  # Skip messages larger than this many bytes
  # services.synapse.bridges.postmoogle.fetch.maxPerRun = 200;  # Messages delivered per account per run
  # services.synapse.bridges.postmoogle.fetch.refresh = null;  # Pause after each poll ends, as a systemd time span

  # ---- modules/server/synapse/matrix.nix -------------------------------
  # services.synapse.bridges.matrix.backlog = 200;        # Records of each kind read again whenever matrix log starts
  # services.synapse.bridges.matrix.busyAfter = 3;        # Records of one log within digestMinutes that make it busy
  # services.synapse.bridges.matrix.catchUpHours = 24;    # Hours back a record may be and still be posted
  # services.synapse.bridges.matrix.digestLines = 5;      # How many of a busy log's newest records a digest shows
  # services.synapse.bridges.matrix.digestMinutes = 10;   # Minutes a busy log's records wait, to come together in one message
  # services.synapse.bridges.matrix.digestStatuses = [ "fail" ];  # Statuses of a busy log's records that the digest shows
  # services.synapse.bridges.matrix.displayName = "Matrix";  # Name the bridge's user shows in the room
  # services.synapse.bridges.matrix.exclude = [ "chat" ];  # Kinds of matrix log not to post
  # services.synapse.bridges.matrix.fileSummaryMinutes = 60;  # Minutes between the summaries of file changes; 0 sends them one by one
  # services.synapse.bridges.matrix.login = "matrix";     # Matrix user name the bridge logs in as
  # services.synapse.bridges.matrix.loginBurstSeconds = 60;  # Seconds in which successful SSH logins from one address are one visit
  # services.synapse.bridges.matrix.matrixPackage = …;    # The matrix command whose logs it follows
  # services.synapse.bridges.matrix.newDeviceHosts = [ ];  # Machines whose network scans and new devices appear in the room
  # services.synapse.bridges.matrix.notifyLogins = false;  # Post successful SSH logins with a mention
  # services.synapse.bridges.matrix.owners = [ the admin user ];  # Matrix users invited to the room, as admins, and notified
  # services.synapse.bridges.matrix.password = "";        # Password of the bridge's Matrix user (login): a long random text
  # services.synapse.bridges.matrix.postErrors = false;   # Post every failure and warning, not just the important ones
  # services.synapse.bridges.matrix.postFileChanges = false;  # Post file changes (fct's commands and fct-watch's changes)
  # services.synapse.bridges.matrix.quietLimit = 6;       # Quiet messages sent one by one within digestMinutes, at most
  # services.synapse.bridges.matrix.refreshMinutes = 60;  # Minutes after which matrix log is started again anyway
  # services.synapse.bridges.matrix.repeatHours = 6;      # Hours the same important news stays quiet after it notified
  # services.synapse.bridges.matrix.roomName = "Matrix";  # Name of the room the logs are posted in
  # services.synapse.bridges.matrix.rules = [ security and device trouble, see the module ];  # Which records are important or urgent; the first rule that takes a record…
  #   each entry has:
  #     match = { };                                      # Record fields the rule needs, as matrix log --json prints them
  #     notify = true;                                    # Whether the records this rule takes are important
  #     pattern = null;                                   # A regular expression the record's text must contain
  #     urgent = false;                                   # Notify each record at once, every time
  # services.synapse.bridges.matrix.skip = [ rsync pairs, Syncthing, git-sync, vdirsyncer, ssh-link ];  # Records not to post at all, whatever the rules say
  #   each entry has:
  #     match = { };                                      # Record fields the rule needs, as matrix log --json prints them
  #     pattern = null;                                   # A regular expression the record's text must contain
  # services.synapse.bridges.matrix.storageCriticalPercent = 90;  # Disk usage percentage that triggers a critical alert in the Matrix room
  # services.synapse.bridges.matrix.storageWarnPercent = 80;  # Disk usage percentage that triggers a warning in the Matrix room
  # services.synapse.bridges.matrix.urgentCatchUpHours = 168;  # Hours back an urgent record may be and still be posted

  # ---- modules/server/synapse/message-log.nix --------------------------
  # services.synapse.logBatchSize = 500;                  # Events read per pass
  # services.synapse.logBodies = true;                    # Include the message text
  # services.synapse.logDatabasePort = 5433;              # Host port for Synapse's Postgres, on 127.0.0.1 only
  # services.synapse.logIntervalSeconds = 30;             # Seconds between passes over the events table
  # services.synapse.logMediaPath = null;                 # Folder to copy attachments into
  # services.synapse.logPath = …;                         # JSON-lines file the messages are added to: alongside the other matrix…
  # services.synapse.logSourcePatterns = <the localparts each bridge posts under>;  # Regular expression per source, matched against user IDs
  # services.synapse.logSources = [ ];                    # Which conversations to log, by the bridge that owns them

  # ---- modules/server/synapse/postmoogle.nix ---------------------------
  # services.synapse.bridges.postmoogle.dataSecret = …;   # Key Postmoogle encrypts the account data it keeps in Matrix with
  # services.synapse.bridges.postmoogle.domains = [ ];    # Email domains to accept mail for
  # services.synapse.bridges.postmoogle.image = "ghcr.io/etkecc/postmoogle@sha256:6b6fa02c230f360d752ba315bf997ee04aded2e90bee7821c9ff1e281042c71f";  # Container image
  # services.synapse.bridges.postmoogle.listen = true;    # Open Postmoogle's SMTP ports on the host
  # services.synapse.bridges.postmoogle.login = "postmoogle";  # Matrix user name the bridge logs in as
  # services.synapse.bridges.postmoogle.openFirewall = true;  # Open the SMTP ports in the firewall
  # services.synapse.bridges.postmoogle.owner = "@<admin>:<serverName>";  # Matrix user who owns the mailbox rooms the bot makes
  # services.synapse.bridges.postmoogle.package = <the image's version with postmoogle-replies.patch>;  # Postmoogle program to run instead of the one in image
  # services.synapse.bridges.postmoogle.password = …;     # Password of the bridge's Matrix user (login)
  # services.synapse.bridges.postmoogle.relay = false;    # Send mail through the relay in relayHost, relayPort, relayUsername and…
  # services.synapse.bridges.postmoogle.relayFrom = null;  # A mail account's smtp block to send all mail through
  # services.synapse.bridges.postmoogle.relayHost = "";   # Server of the relay (relay), or ""
  # services.synapse.bridges.postmoogle.relayPassword = …;  # Password at the relay
  # services.synapse.bridges.postmoogle.relayPort = …;    # Port of the relay, as text
  # services.synapse.bridges.postmoogle.relayUsername = …;  # Login name at the relay
  # services.synapse.bridges.postmoogle.setupRooms = true;  # Let the bot make a room for each fetched mailbox that has none
  # services.synapse.bridges.postmoogle.smtpPort = 25;    # Host port for incoming mail (SMTP)
  # services.synapse.bridges.postmoogle.submissionPort = 587;  # Host port for SMTP submission over TLS

  # ---- modules/server/synapse/room-analyzer.nix ------------------------
  # services.synapse.roomAnalyzer.apiKey = config.services.cliproxyapi.apiKey;  # Bearer token for endpoint
  # services.synapse.roomAnalyzer.endpoint = "http://127.0.0.1:${cliproxyapi port}/v1/chat/completions";  # Full URL of the OpenAI-style chat API to ask
  # services.synapse.roomAnalyzer.httpTimeout = 120;      # Seconds to wait for a model to answer
  # services.synapse.roomAnalyzer.login = "ollama";       # Matrix user name the bot posts as
  # services.synapse.roomAnalyzer.model = "claude-haiku-5-5";  # Model to ask, for rooms that do not name their own
  # services.synapse.roomAnalyzer.password = "";          # Password of the bot's Matrix user (login)
  # services.synapse.roomAnalyzer.rooms = [ ];            # Rooms to act on, and what to do in each
  #   each entry has:
  #     apiKey = null;                                    # Bearer token for this room's endpoint
  #     contains = false;                                 # Match every room whose name contains match
  #     enable = true;                                    # Use this rule
  #     endpoint = null;                                  # Where to ask, for this room only
  #     match = …;                                        # The room: its exact name, alias or room ID
  #     model = null;                                     # Model for this room; null uses the top-level model
  #     prefix = false;                                   # Match every room whose name starts with match
  #     prompt = …;                                       # The system prompt for this room
  #     replaceOriginal = false;                          # Post the original and the answer as one message
  #     skipWhen = "NONE";                                # An answer equal to this, or empty, posts nothing
  # services.synapse.roomAnalyzer.separator = "────────────────────";  # Line between the original message and the answer

  # ---- modules/server/synapse/rss.nix ----------------------------------
  # services.synapse.bridges.rss.feeds = { };             # Feeds to post, as name = URL
  # services.synapse.bridges.rss.fetchTimeout = 30;       # Seconds to wait for one feed
  # services.synapse.bridges.rss.initialItems = 3;        # How many existing items to post when a feed is first seen
  # services.synapse.bridges.rss.intervalSeconds = 900;   # Seconds between passes over every feed
  # services.synapse.bridges.rss.login = "rssbot";        # Matrix user name the bridge logs in as
  # services.synapse.bridges.rss.maxImageBytes = 5242880;  # Largest image to attach to an item, in bytes
  # services.synapse.bridges.rss.owners = [ the admin user ];  # Matrix users invited to each feed room, as admins
  # services.synapse.bridges.rss.password = "";           # Password of the bridge's Matrix user (login)
  # services.synapse.bridges.rss.summaryChars = 400;      # How much of each item's text to post, in characters
  # services.synapse.bridges.rss.userAgent = "matrix-rss-bridge";  # User-Agent to send

  # ---- modules/server/synapse/signal.nix -------------------------------
  # services.synapse.bridges.signal.image = "dock.mau.dev/mautrix/signal:v26.12";  # Container image, from mautrix's own registry (dock.mau.dev)
  # services.synapse.bridges.signal.watchdog = true;      # Restart the bridge when it keeps failing to reach Signal

  # ---- modules/server/synapse/sms.nix ----------------------------------
  # services.synapse.bridges.sms.appservice = { };        # The appservice the SMS users belong to (the KDE Connect bridge's): id,…
  # services.synapse.bridges.sms.deviceOwners = { };      # Whose each phone is, by its name (its networking.hostName)
  # services.synapse.bridges.sms.jobTimeoutSeconds = 600;  # How long a text written in Matrix waits for its phone, in seconds
  # services.synapse.bridges.sms.observers = [ ];         # More Matrix users invited to every room the bridge makes
  # services.synapse.bridges.sms.port = 8090;             # Port the bridge listens on, for Synapse and for the phones
  # services.synapse.bridges.sms.userPrefix = "sms_";     # Name prefix for the per-number users and the bridge's bot

  # ---- modules/server/synapse/whatsapp.nix -----------------------------
  # services.synapse.bridges.whatsapp.image = "dock.mau.dev/mautrix/whatsapp:v26.08";  # Container image, from mautrix's own registry (dock.mau.dev)

  # ---- modules/server/t3code -------------------------------------------
  # services.t3code.address = …;                          # This machine's Tailscale address, where T3 Code answers on the tailnet
  # services.t3code.cpu = "4";                            # CPUs the sandbox may use (OpenShell's --cpu: 2, 500m, …)
  # services.t3code.dataPath = "/sandbox/data";           # Where the volume is inside the sandbox (T3CODE_HOME is its t3/ folder)
  # services.t3code.memory = "8Gi";                       # Memory the sandbox may use (OpenShell's --memory: 4Gi, 512Mi, …)
  # services.t3code.packages = with pkgs; [ openssh gh nodejs python3 gnumake ];  # Programs in T3 Code's image besides openshell.sandboxPackages
  # services.t3code.port = 3773;                          # Port T3 Code answers on, on this machine's tailnet address
  # services.t3code.sandboxName = "t3";                   # Name of the OpenShell sandbox T3 Code runs in (openshell sandbox connect…
  # services.t3code.skillPool = null;                     # Folder of public skills to offer in pm shell skill
  # services.t3code.skillSettings = { };                  # Project shell defaults for each selected skill by name
  #   each named entry has:
  #     adb = false;                                      # Turn on the host ADB connection when online
  #     builds = false;                                   # Turn on device and system builds through pmc
  #     environment = { };                                # Non-secret defaults for pm shell env
  #     packages = [ ];                                   # Package names accepted by pm shell package add
  #     paths = [ ];                                      # Host shares to mount when present
  #       paths.mode = "r";                               # Access to existing host files and directories
  #       paths.source = …;                               # Host path, absolute or starting with ~/ for the shell owner
  #       paths.target = …;                               # Mount location under /sandbox
  # services.t3code.volume = "matrix-t3code";             # Docker volume with T3 Code's state, the projects and Claude Code's and…

  # ---- modules/server/taiga --------------------------------------------
  # services.taiga.admin.email = …;                       # Address of the superuser
  # services.taiga.admin.password = …;                    # Password of the superuser
  # services.taiga.admin.username = …;                    # User name of Taiga's superuser
  # services.taiga.dataPath = "/var/lib/taiga";           # Folder where Taiga keeps its data
  # services.taiga.database.name = …;                     # Name of Taiga's Postgres database
  # services.taiga.database.password = …;                 # Password of that database user
  # services.taiga.database.user = …;                     # User Taiga logs in to its Postgres database as
  # services.taiga.openFirewall = true;                   # Open port in the firewall
  # services.taiga.port = 8009;                           # Host port Taiga's frontend is published on
  # services.taiga.secretKey = …;                         # Django's secret key for Taiga's back end (SECRET_KEY): it signs logins and…
  # services.taiga.user = …;                              # The user Taiga's folders belong to, who may also use docker without sudo:…

  # ---- modules/server/vaultwarden --------------------------------------
  # services.vaultwarden.adminToken = "";                 # The admin page's token as an Argon2 hash ($argon2id$…), never the token…
  # services.vaultwarden.bitwardenSync.credentialsFile = "<user's home>/.config/matrix/vaultwarden-bitwarden.json";  # The two accounts' logins, as JSON, readable by its owner only. { "source":…
  # services.vaultwarden.bitwardenSync.enable = true;     # Keep a copy of the vault in a bitwarden.com account
  # services.vaultwarden.bitwardenSync.interval = "*:0/15";  # How often to look for changes, as a systemd calendar time
  # services.vaultwarden.bitwardenSync.user = …;          # The main user, whose home holds credentialsFile
  # services.vaultwarden.dnsName = …;                     # This machine's MagicDNS name, its address on the tailnet (tailscaleServe)
  # services.vaultwarden.importFrom = null;               # A folder with another server's vault, moved in at the first start
  # services.vaultwarden.openFirewall = true;             # Open ports 80 and 443 in the firewall, on a domain
  # services.vaultwarden.publicDomain = null;             # Its domain on the open internet, whose DNS points at this machine
  # services.vaultwarden.tailnetProxyPort = 8223;         # Port of the small nginx between tailscale serve and Vaultwarden, on the…
  # services.vaultwarden.tailscalePath = "/vault";        # The path of the address on the tailnet, like "/vault"
  # services.vaultwarden.tailscaleServe = false;          # Serve it on the tailnet only, at https://<this…
  # services.vaultwarden.tailscaleServePort = 443;        # HTTPS port on the tailnet: 443, 8443 or 10000

  # ---- modules/server/wazuh --------------------------------------------
  # services.wazuh.dataPath = "/var/lib/wazuh";           # Folder where Wazuh keeps its data
  # services.wazuh.openFirewall = true;                   # Open port and the agent/API ports in the firewall
  # services.wazuh.port = 8008;                           # Host port the Wazuh dashboard is published on
  # services.wazuh.user = …;                              # The user Wazuh's folders belong to, who may also use docker without sudo:…

  # ── The user (home-manager) ─────────────────────────────────────────────
  home-manager.users.${user} = {
    imports = [
      ../../modules/home-manager/firewall.nix                # the ports its apps ask for (opened above)

      # ── Matrix system (matrix/home) ─────────────────────────────────────
      # ../../matrix/home/fct                             # cp, mv, rm, curl, wget, scp, rsync and git clone, with a log and a trash,
      # ../../matrix/home/git-sync                        # Keeps a list of git repositories cloned and pulled
      # ../../matrix/home/inotify                         # Runs a command whenever a watched file or folder changes
      # ../../matrix/home/path-picker                     # A keyboard file picker, fullscreen in a terminal, in place of
      # ../../matrix/home/project-manager                 # `pm` (projects, branches, git shortcuts) and `pmc`
      # ../../matrix/home/ssh                             # The SSH client: this user's keys and connection settings
      # ../../matrix/home/storage-manager                 # `sm`, a command that manages the music library
      # ../../matrix/home/sync-backup-manager             # Copies folders between machines and keeps borg backups
      # ../../matrix/home/syncthing                       # Keeps folders in sync between machines, with no web UI
      # ../../matrix/home/vdirsyncer-sync                 # Syncs calendars and tasks with Nextcloud on a timer
      # ../../matrix/home/zsh                             # The shell, with this repo's prompt, aliases and small commands

      # ── Apps ────────────────────────────────────────────────────────────
      # ../../modules/home-manager/apps/anythingllm       # The AnythingLLM desktop app (an AI chat app)
      # ../../modules/home-manager/apps/codex             # OpenAI's Codex in the terminal, through <host>'s CLIProxyAPI
      # ../../modules/home-manager/apps/deemix            # A command-line music downloader for Deezer
      # ../../modules/home-manager/apps/discord           # The Discord desktop app, reaching Discord the way the host file says
      # ../../modules/home-manager/apps/ghostty           # The Ghostty terminal, with its colors and key binds
      # ../../modules/home-manager/apps/git               # git, with your name and email and a few safe defaults
      # ../../modules/home-manager/apps/glab              # The GitLab command line, logged in with the token the host file gives
      # ../../modules/home-manager/apps/jetbrains         # The JetBrains Toolbox, with Vim keys for its IDEs
      # ../../modules/home-manager/apps/kdeconnect        # KDE Connect, the link between this machine and the phone
      # ../../modules/home-manager/apps/khal              # A calendar in the terminal, reading the calendars vdirsyncer syncs
      # ../../modules/home-manager/apps/lmms              # The LMMS music studio, sharp on the Wayland desktop
      # ../../modules/home-manager/apps/mpd               # The MPD music player daemon, running on this machine
      # ../../modules/home-manager/apps/nvim              # Neovim, with this repo's config, theme and language tools
      # ../../modules/home-manager/apps/picker            # The basic picker: pick one line from a list, in a small menu
      # ../../modules/home-manager/apps/python            # A Python environment; each file here is one
      # ../../modules/home-manager/apps/qutebrowser       # A keyboard-driven web browser, with this repo's config
      # ../../modules/home-manager/apps/rclone            # The rclone cloud storage tool, with your accounts set up
      # ../../modules/home-manager/apps/rmpc              # A music player in the terminal, for an MPD here or on another host
      # ../../modules/home-manager/apps/thunderbird       # The Thunderbird mail app
      # ../../modules/home-manager/apps/tmux              # The terminal multiplexer, with this repo's keys, colors and plugins
      # ../../modules/home-manager/apps/todoman           # The `todo` task list in the terminal
      # ../../modules/home-manager/apps/vdirsyncer        # Keeps a local copy of the Nextcloud calendars and tasks
      # ../../modules/home-manager/apps/vim               # Vim with clipboard shortcuts for selections and lines
      # ../../modules/home-manager/apps/wezterm           # The WezTerm terminal
      # ../../modules/home-manager/apps/zen               # The default web browser for the desktop, links and web pages

      # ── Services ────────────────────────────────────────────────────────
      # ../../modules/home-manager/services/mpd-mpris     # Media keys and players control an MPD on another machine
      # ../../modules/home-manager/services/tmux-activity  # Shows per-window status icons in tmux
      # ../../modules/home-manager/services/tmux-branch-open  # Alt+u opens a project branch in a new tmux window
      # ../../modules/home-manager/services/tmux-script-run  # Alt+m runs a script from the current project
      # ../../modules/home-manager/services/tmux-server   # Starts the tmux server in the background

      # ── Desktop and programs ────────────────────────────────────────────
      # ../../modules/home-manager/desktop/dank-material-shell  # The bar, launcher, notifications and lock screen
      # ../../modules/home-manager/desktop/main           # Hyprland, Niri and Umbriel with shared app and volume shortcuts

      # ── Package sets (profiles/home) ────────────────────────────────────
      # ../../profiles/home/cli-android.nix               # Build Android apps on a machine with no screen (a server)
      # ../../profiles/home/cli-base.nix                  # Everyday terminal tools, wanted on every machine
      # ../../profiles/home/cli-cloud.nix                 # Command-line tools for cloud providers (Google Cloud SDK)
      # ../../profiles/home/cli-fdroid.nix                # Tools for building and publishing F-Droid apps
      # ../../profiles/home/cli-network.nix               # Network tools: arp-scan, aria2, and SMB share mounting
      # ../../profiles/home/cli-penetration.nix           # Security testing tools: the whole RedNix toolkit (~700 tools), from nixpkgs-unstable
      # ../../profiles/home/cli-rom.nix                   # Tools for flashing and unpacking Android phone ROMs
      # ../../profiles/home/cli-system-programming.nix    # Compilers and debuggers for C/C++, Rust, Go and Zig
      # ../../profiles/home/default-apps.nix              # Which program opens which kind of file
      # ../../profiles/home/desktop-base.nix              # Everyday desktop apps: files, browser, office, remote desktop
      # ../../profiles/home/ide-android.nix               # Android and Flutter development setup
      # ../../profiles/home/ide-animation.nix             # 3D and game tools: Blender and Unity Hub
      # ../../profiles/home/ide-database.nix              # A database client (DBeaver)
      # ../../profiles/home/media-base.nix                # Everyday desktop apps: chat, notes, video, images, calendar
      # ../../profiles/home/media-game.nix                # Games: Steam and Lutris, plus Wine tools for Windows games
      # ../../profiles/home/media-music.nix               # Audio tools: Audacity, cmus, ffmpeg, and demucs (splits songs)
    ];

    home.username = user;
    home.homeDirectory = home;
    home.stateVersion = "25.05";
    programs.home-manager.enable = true;   # the `home-manager` command

    # ── Settings of the home-manager modules ──────────────────────────────

    # ---- modules/home-manager/projects.nix -----------------------------
    # home.projectsDirectory = "${config.home.homeDirectory}/Projects";  # Folder that holds the git projects, as <project>/branches/<branch>. pm,…

    # ---- matrix/home/fct -----------------------------------------------
    # programs.fct.browser.enable = true;                 # Hand every download the browser starts to aria2c, through fct
    # programs.fct.everywhere.commands = [ … ];           # Commands that get a shim
    # programs.fct.everywhere.enable = true;              # Log these commands when any of your programs runs them, not only your shell
    # programs.fct.everywhere.ignore = [ "~/.local/share/Trash" "~/.local/state" "~/.local/share/matrix" "~/.npm" "~/.cargo" "~/.gradle" "~/go/pkg" "~/.pub-cache" ];  # Folders whose changes are not logged. ~/ is the home folder
    # programs.fct.everywhere.maxRecordsPerMinute = 120;  # Most shim records written per minute
    # programs.fct.logPath = …;                           # File every fct event is appended to, one JSON record per line

    # ---- matrix/home/git-sync ------------------------------------------
    # services.git-sync.fallbackDelay = "2min";           # How long after login the first sync of each repo runs
    # services.git-sync.logPath = …;                      # File every git-sync event is appended to, one JSON record per line
    # services.git-sync.repos = [ ];                      # Git repositories to keep in sync
    #   each entry has:
    #     autoCommit = false;                             # Commit whatever is sitting dirty before pulling, with commitMessage
    #     autoPull = true;                                # git pull --rebase --autostash on every run
    #     autoPush = false;                               # git push on every run
    #     branch = "";                                    # Branch to clone
    #     commitMessage = "chore: auto-sync";             # Commit message used by autoCommit
    #     interval = "30min";                             # How often to run, as a systemd time span
    #     minFreeSpaceMB = 1024;                          # Refuse to clone/pull/commit/push if this repo's filesystem has less than…
    #     name = …;                                       # Repo identifier — becomes the unit name and appears in matrix log / the…
    #     path = …;                                       # Local directory this repo lives in
    #     url = …;                                        # Git remote to clone from when path doesn't exist yet, and the default…

    # ---- matrix/home/inotify -------------------------------------------
    # services.inotify.logPath = …;                       # Log file that gets one JSON line per event
    # services.inotify.retryDelay = "30s";                # How long systemd waits before restarting a watcher that died
    # services.inotify.watches = [ ];                     # The watches to run: a path and a command each
    #   each entry has:
    #     command = …;                                    # Shell code run on every event (bash, with set -eo pipefail)
    #     events = [ "close_write" "moved_to" "create" ];  # The inotify events that run the command
    #     excludes = [ ];                                 # Regexes (POSIX extended) for paths to ignore
    #     graphical = false;                              # Set to true if the command needs the desktop session
    #     name = …;                                       # Short name, used in the service name and in the logs
    #     packages = [ ];                                 # Packages to put on PATH for the command, ahead of the profiles
    #     path = …;                                       # Folder or file to watch
    #     recursive = false;                              # Watch the whole tree below path, not just its top level
    #     trackMoves = false;                             # Tell the command what a renamed file was called before, as "$3"

    # ---- matrix/home/path-picker ---------------------------------------
    # programs.pathPicker.adbPort = 5555;                 # The port your phones listen for adb on over the network
    # programs.pathPicker.aliases = { };                  # Short names for folders: typing "p matrix" searches ~/Projects
    # programs.pathPicker.excludeDirs = [ ".git" "node_modules" ".cache" ".direnv" "__pycache__" ".venv" "result" ];  # Names left out of every search
    # programs.pathPicker.excludePaths = [ ];             # Whole folders that searches leave out
    # programs.pathPicker.machines = <this host, and every host of the Matrix it may reach (matrix.machine.access)>;  # The machines the picker opens, by name (hosts/<name>). alt+e goes from one…
    # programs.pathPicker.maxDepth = null;                # How many folder levels below the current one a search goes
    # programs.pathPicker.maxResults = 1500;              # The most matches one search lists
    # programs.pathPicker.startPath = null;               # Where a dialog opens until something is picked, whatever the app asked for
    # programs.pathPicker.terminal = [ "${pkgs.ghostty}/bin/ghostty" "--gtk-single-instance=false" "--class=matrix.path-picker" … "-e" ];  # The terminal command the picker runs in, ending in its "run this" flag

    # ---- matrix/home/project-manager -----------------------------------
    # services.project-manager.pmc.buildMemory = "25%";   # Soft RAM threshold for build clients in pmc.slice
    # services.project-manager.pmc.enable = false;        # Install pmc, which builds, runs, signs and publishes projects — Android…
    # services.project-manager.pmc.fdroidRepo = <home>/Opt/fdroid-repo;  # Your release repository for pmc publish myrepo and pmc repo manage myrepo
    # services.project-manager.pmc.fdroidTestRepo = <home>/Opt/fdroid-test-repo;  # Your test repository for pmc test and pmc repo manage test
    # services.project-manager.projectsRoot = config.home.projectsDirectory (<home>/Projects);  # Folder that holds all projects

    # ---- matrix/home/ssh -----------------------------------------------
    # programs.ssh.acceptedHosts = [ ];                   # Host keys accepted by hand on any machine, as known_hosts lines
    # programs.ssh.authorizedKeys = …;                    # The keys that may log in here, on a public machine (<host>)
    # programs.ssh.knownHosts = …;                        # The machines' host keys, as known_hosts lines
    # programs.ssh.knownHostsOld = …;                     # The host keys known before, written to ~/.ssh/known_hosts.old
    # programs.ssh.privateKey = …;                        # The private half of this machine's group's key pair (~/.ssh/id_rsa)
    # programs.ssh.publicKey = …;                         # The public half of that key pair (~/.ssh/id_rsa.pub)

    # ---- matrix/home/storage-manager -----------------------------------
    # services.storage-manager.logPath = "~/.local/share/matrix/${hostName}-storage_logs.json";  # JSON log, one line per install, replace, repair or tidy
    # services.storage-manager.music.arl = …;             # Deezer login cookie (ARL) that deemix signs in with
    # services.storage-manager.music.artistsPath = "";    # Where downloads are filed, as Artist/Album/Track folders
    # services.storage-manager.music.bitrate = "flac";    # Audio quality to download from Deezer
    # services.storage-manager.music.deepCachePath = …;   # What check-songs --deep has already decoded, and what it found
    # services.storage-manager.music.deepJobs = 4;        # How many files check-songs --deep decodes at once
    # services.storage-manager.music.formats = [ "flac" "mp3" "m4a" "opus" "ogg" "wav" ];  # File extensions that count as music
    # services.storage-manager.music.healthPath = …;      # The last sm music health check-songs report, as JSON
    # services.storage-manager.music.indexMaxAge = 86400;  # Seconds before a search rebuilds the index instead of reading it
    # services.storage-manager.music.indexPath = …;       # The cached library scan
    # services.storage-manager.music.libraryPaths = [ config.services.storage-manager.music.artistsPath ];  # Folders of music you already own, so search can mark it
    # services.storage-manager.music.lists.albums = true;  # Install the account's favourite albums, whole
    # services.storage-manager.music.lists.batch = 50;    # Most songs downloaded in one run; the rest come in the next runs
    # services.storage-manager.music.lists.enable = false;  # Turn on installing the Deezer account's own lists, every interval
    # services.storage-manager.music.lists.exclude = [ ];  # Playlists and albums to leave out, by name or Deezer id
    # services.storage-manager.music.lists.interval = "30min";  # How often the lists are read (a systemd time span)
    # services.storage-manager.music.lists.lovedTracks = true;  # Install the account's loved tracks (the heart)
    # services.storage-manager.music.lists.playlistFiles = true;  # Write each Deezer playlist as an MPD playlist in playlistsPath
    # services.storage-manager.music.lists.playlists = "all";  # Which of the account's playlists to install
    # services.storage-manager.music.minDuration = 30;    # Tracks shorter than this many seconds are reported as too short
    # services.storage-manager.music.mirror.compareEvery = 21600;  # Seconds between byte-by-byte comparisons of a slice of the songs
    # services.storage-manager.music.mirror.compareMegabytes = 8192;  # Megabytes each comparison reads
    # services.storage-manager.music.mirror.enable = false;  # Turn on keeping a copy of the library on a phone, the same as the library
    # services.storage-manager.music.mirror.interval = "15min";  # How often to look at the phone (a systemd time span)
    # services.storage-manager.music.mirror.maxDelete = 50;  # Most songs one run may delete from the phone
    # services.storage-manager.music.mirror.minBattery = 20;  # Lowest battery percent the phone may copy at, unless charging
    # services.storage-manager.music.mirror.mpd.host = "";  # The phone's MPD, told to look for new songs after a copy
    # services.storage-manager.music.mirror.mpd.password = "";  # Password of the phone's MPD, if it wants one
    # services.storage-manager.music.mirror.mpd.port = 6600;  # Port of the phone's MPD
    # services.storage-manager.music.mirror.playlistsPath = "";  # The phone's MPD playlist folder (its playlist_directory)
    # services.storage-manager.music.mirror.target = "";  # The phone's copy of the artist folder (same forms as artistsPath)
    # services.storage-manager.music.mirror.termux = false;  # Ask the phone for its Wi-Fi and battery before copying
    # services.storage-manager.music.mirror.wifiOnly = true;  # Copy only while the phone is on Wi-Fi (needs termux)
    # services.storage-manager.music.mpd.enable = false;  # Read the library from MPD instead of walking the filesystem
    # services.storage-manager.music.mpd.host = "127.0.0.1";  # Address of the MPD server that indexes this library
    # services.storage-manager.music.mpd.password = "";   # MPD password, if it wants one
    # services.storage-manager.music.mpd.port = 6600;     # MPD's port
    # services.storage-manager.music.mpd.stripPrefix = "";  # Leading folder to cut from MPD's paths to match artistsPath
    # services.storage-manager.music.mpd.timeout = 120;   # Seconds to wait for MPD before giving up
    # services.storage-manager.music.playlistsPath = "";  # Folder of MPD playlists (.m3u) beside the library
    # services.storage-manager.music.pull.source = "";    # The machine and folder that hold the full music collection
    # services.storage-manager.music.pull.subdir = "Music";  # Subfolder of the source that pull lists, kept in the path
    # services.storage-manager.music.pull.target = "";    # Local folder that pulled files are copied into
    # services.storage-manager.music.room.enable = false;  # Run a bot that installs music links posted to a Matrix room
    # services.storage-manager.music.room.homeserver = "";  # Base URL of the Matrix homeserver to log in to
    # services.storage-manager.music.room.installTimeout = 1800;  # Seconds to let one install run before killing it
    # services.storage-manager.music.room.login = "musicbot";  # User name (localpart) of the bot's Matrix account
    # services.storage-manager.music.room.maxLinks = 4;   # Most links installed from one message; 0 means no limit
    # services.storage-manager.music.room.name = "Music";  # Name given to the room when the bot creates it
    # services.storage-manager.music.room.owners = [ ];   # Matrix IDs invited to the room; only their links are installed
    # services.storage-manager.music.room.password = "";  # Password of the bot's Matrix account
    # services.storage-manager.music.room.replyLines = 0;  # How many last lines of sm output to post back; 0 means all
    # services.storage-manager.music.room.statePath = …;  # File that keeps the room id and sync token
    # services.storage-manager.music.searchLimit = 40;    # How many results a search asks Deezer for
    # services.storage-manager.music.sshOptions = [ … ];  # Extra options for every SSH connection sm makes
    # services.storage-manager.music.stagingPath = …;     # Local folder downloads land in before they are filed
    # services.storage-manager.music.youtube.format = "opus";  # Audio format to save YouTube downloads in
    # services.storage-manager.music.youtube.playerClients = [ "web_embedded" "tv" "android_vr" "web" ];  # The YouTube player clients yt-dlp may use, in order
    # services.storage-manager.music.youtube.searchLimit = 10;  # How many YouTube results to fetch alongside Deezer's
    # services.storage-manager.statePath = …;             # Folder for files sm can rebuild: the index and deemix config

    # ---- matrix/home/sync-backup-manager -------------------------------
    # services.sync-backup-manager.backupRetryDelay = "1min";  # How long to wait before retrying a failed backup
    # services.sync-backup-manager.backups = <matrix.machine.sync.backups in this machine's host file>;  # Borg backups with history
    #   each entry has:
    #     compression = "zstd";                           # Borg compression, e.g. "zstd", "lz4", "none"
    #     continueOnBattery = null;                       # Override, for this backup only, whether this host may run it while…
    #     continueOnMobileData = null;                    # Override, for this backup only, whether this host may run it over a…
    #     encryption = "none";                            # Borg encryption mode used when the repository is created
    #     excludes = [ ];                                 # Patterns not to back up
    #     interval = "1d";                                # How often to run, as a systemd time span
    #     keep = { daily = 7; monthly = 6; weekly = 4; };  # How many archives to keep per period, passed to borg prune as…
    #     loopTree = false;                               # One archive per entry directly under source — hidden ones included —…
    #     minBatteryPercent = null;                       # Override, for this backup only, the charge level below which a discharging…
    #     minFreeSpaceMB = 1024;                          # Refuse to run if the repository's filesystem has less than this much free…
    #     name = …;                                       # Backup name — the unit name, and the archive prefix
    #     passphraseFile = "";                            # File holding the repository passphrase, read at run time
    #     repository = …;                                 # Borg repository path
    #     requireMount = "";                              # A path that must be a mount point before this backup will run
    #     source = …;                                     # Directory to back up
    # services.sync-backup-manager.fallbackDelay = "2min";  # How long after boot the first scheduled sync runs
    # services.sync-backup-manager.logPath = "~/.local/share/matrix/${hostName}-sync_backup_logs.json";  # File every sync-backup-manager event is appended to, one JSON record per…
    # services.sync-backup-manager.notify.enable = false;  # Show desktop popups for the backups and syncs of every machine
    # services.sync-backup-manager.pairs = <matrix.machine.sync.pairs in this machine's host file>;  # Folders to copy from a source to a target
    #   each entry has:
    #     continueOnBattery = null;                       # Override, for this pair only, whether a host involved in it may run while…
    #     continueOnMobileData = null;                    # Override, for this pair only, whether a host involved in it may run over a…
    #     deleteTarget = false;                           # Delete files in the target that no longer exist in the source, making the…
    #     excludes = [ ];                                 # Patterns not to sync
    #     ignore = [ ];                                   # Patterns not to sync, written as in Syncthing's ignore list…
    #     interval = …;                                   # How often to sync — a systemd time span, or "inotify:<fallback>" to sync…
    #     isFile = false;                                 # Set when the pair is a single file rather than a directory
    #     loopTree = false;                               # Sync each entry directly under source — hidden ones included — as its own…
    #     minBatteryPercent = null;                       # Override, for this pair only, the charge level below which a discharging…
    #     minFreeSpaceMB = 1024;                          # Refuse to sync if the target's filesystem has less than this much free…
    #     move = false;                                   # false leaves the source alone, true deletes every synced file immediately,…
    #     name = …;                                       # Pair name — becomes the unit name and appears in matrix log sync
    #     requireMount = "";                              # A path that must be a mount point before this pair will sync
    #     silent = false;                                 # Skip logging for this pair
    #     source = …;                                     # { path } locally, or { host, path } for a remote source
    #     target = …;                                     # { path } locally, or { host, path } for a remote target
    # services.sync-backup-manager.retryDelay = "10s";    # How long to wait before retrying a failed sync

    # ---- matrix/home/syncthing -----------------------------------------
    # services.syncthing.deviceCert = …;                  # This machine's Syncthing certificate (cert.pem), which its device ID comes…
    # services.syncthing.deviceIds = …;                   # Every machine's Syncthing device ID, by its name
    # services.syncthing.deviceKey = …;                   # This machine's Syncthing private key (key.pem)
    # services.syncthing.mobileData = <true, unless this machine's matrix.machine says consumableNetwork = true and sync.continueOnMobileData = false>;  # Whether Syncthing may sync over mobile data. false: while this machine is…
    # services.syncthing.openFirewall = false;            # Open Syncthing's port, 22000 (TCP and QUIC), on every network card

    # ---- matrix/home/vdirsyncer-sync -----------------------------------
    # services.vdirsyncer-sync.autoDiscover = true;       # Run vdirsyncer discover before every sync
    # services.vdirsyncer-sync.dataPath = …;              # Folder created (mode 750) for vdirsyncer's data
    # services.vdirsyncer-sync.interval = "*:0/15";       # How often to run, as a systemd OnCalendar= expression
    # services.vdirsyncer-sync.requireMount = "";         # A path that must be mounted before a sync runs
    # services.vdirsyncer-sync.sequential = true;         # Sync one calendar at a time instead of all at once

    # ---- matrix/home/zsh -----------------------------------------------
    # programs.zsh.machines = { };                        # Machines used for ssh-<machine> shortcuts

    # ---- modules/home-manager/apps/anythingllm -------------------------
    # programs.anythingllm.package = <the AnythingLLM AppImage, wrapped to run on NixOS>;  # The AnythingLLM build; a host may set a copy that uses the DPI proxy

    # ---- modules/home-manager/apps/codex -------------------------------
    # programs.codex.cliproxyapi.apiKey = "";             # CLIProxyAPI's client key (services.cliproxyapi.apiKey on its machine);…
    # programs.codex.cliproxyapi.model = "gpt-6.3-astra";  # The model Codex starts with: one CLIProxyAPI lists (GET <url>/models)
    # programs.codex.cliproxyapi.url = …;                 # CLIProxyAPI's OpenAI-style address, which Codex sends every request to.…

    # ---- modules/home-manager/apps/deemix ------------------------------
    # programs.deemix.arl = …;                            # The Deezer login cookie (ARL) deemix signs in with, when enable is on
    # programs.deemix.enable = false;                     # Turn on the deemix command, with its Deezer login cookie in ~/.config/deemix
    # programs.deemix.package = <deemix, with deezer-py patched to download again>;  # The deemix this module installs, and other modules (storage-manager) run

    # ---- modules/home-manager/apps/git ---------------------------------
    # programs.git.allowedSigningKey = …;                 # The main SSH key's public half, whose signatures git trusts under your email

    # ---- modules/home-manager/apps/glab --------------------------------
    # programs.glab.host = "gitlab.com";                  # The GitLab server glab logs in to, by its host name
    # programs.glab.package = pkgs.glab;                  # The glab package to install; a host may set its own copy
    # programs.glab.token = "";                           # The Personal Access Token (scope: api) glab logs in with; empty writes no…

    # ---- modules/home-manager/apps/jetbrains ---------------------------
    # programs.jetbrains.package = pkgs.jetbrains-toolbox;  # The JetBrains Toolbox to install; a host may set its own copy

    # ---- modules/home-manager/apps/kdeconnect --------------------------
    # programs.kdeconnect.certificate = …;                # This machine's KDE Connect certificate (certificate.pem)
    # programs.kdeconnect.configText = …;                 # KDE Connect's own config file (this machine's name and settings)
    # programs.kdeconnect.openFirewall = true;            # Open ports 1714-1764 so the phone can find and reach this machine
    # programs.kdeconnect.privateKey = …;                 # This machine's KDE Connect private key (privateKey.pem)
    # programs.kdeconnect.trustedDevices = …;             # The devices this machine is paired with (KDE Connect's trusted_devices file)

    # ---- modules/home-manager/apps/khal --------------------------------
    # programs.khal.calendarName = "nextcloud";           # A label for the calendar group in khal's config; cosmetic only
    # programs.khal.calendarPath = <vdirsyncer's calendarPath when the vdirsyncer app is imported, otherwise "${config.xdg.dataHome}/calendars">;  # The folder khal reads events from
    # programs.khal.dbPath = …;                           # Path to khal's own sqlite cache of parsed events
    # programs.khal.defaultCollection = "personal";       # The calendar khal new uses when none is given
    # programs.khal.timezone = <the system time zone (time.timeZone), else "UTC">;  # Time zone for events, e.g. "Europe/Istanbul"

    # ---- modules/home-manager/apps/mpd ---------------------------------
    # programs.mpd.musicDirectory = …;                    # Where the music library lives
    # programs.mpd.port = 6600;                           # Port MPD listens on, bound to localhost

    # ---- modules/home-manager/apps/picker ------------------------------
    # programs.picker.command = [ "${pkgs.fuzzel}/bin/fuzzel" "--dmenu" "--prompt={prompt}" "--placeholder={placeholder}" … ];  # The menu the picker shows, as a program and its arguments
    # programs.picker.inputCommand = [ "${pkgs.fuzzel}/bin/fuzzel" "--dmenu" "--prompt-only={prompt}" "--placeholder={placeholder}" … ];  # The menu that asks for a line of text (matrix-picker --input), as a…
    # programs.picker.passwordArgs = [ "--password" ];    # What inputCommand gets added to hide the text while it is typed…

    # ---- modules/home-manager/apps/qutebrowser -------------------------
    # programs.qutebrowser.adblock.hideElements = true;   # Hide the parts of pages the lists name as ads (element hiding)
    # programs.qutebrowser.adblock.lists = <uBlock Origin's default lists (EasyList, EasyPrivacy, Peter Lowe's, and its own Ads, Privacy, Badware risks, Quick fixes and Unbreak), and HaGeZi's Multi PRO mini>;  # Filter lists to block with, as web addresses of ABP-style .txt lists
    # programs.qutebrowser.adblock.updateDays = 2;        # Days the lists may age before qutebrowser is asked to download them again
    # programs.qutebrowser.adblock.youtube = true;        # Take the ads out of YouTube's videos and hide its ad shelves and banners
    # programs.qutebrowser.networkLogin = true;           # While qutebrowser runs, warn when the network this machine joined wants a…
    # programs.qutebrowser.routes.enable = true;          # VPN and Tor in qutebrowser, for one tab or for all of it, from the runner…
    # programs.qutebrowser.routes.fallbackDns = [ "1.1.1.1" "9.9.9.9" ];  # DNS servers asked through a VPN that names none of its own
    # programs.qutebrowser.routes.logins = { };           # The user name and password of each VPN that asks for them, by the name of…
    #   each named entry has:
    #     password = …;                                   # The VPN's password
    #     user = …;                                       # The VPN's user name
    # programs.qutebrowser.routes.ovpnFiles = { };        # Files linked into ovpnFolder, by name: the .ovpn files and what they need…
    # programs.qutebrowser.routes.ovpnFolder = "${config.xdg.dataHome}/qutebrowser/ovpn";  # Where the VPNs are: one OpenVPN .ovpn file each, named in the runner as…
    # programs.qutebrowser.routes.port = 9909;            # The port of matrix-qute-route on 127.0.0.1 (qutebrowser's content.proxy)
    # programs.qutebrowser.routes.strictWebRTC = false;   # Keep WebRTC's UDP off every page, not only the ones that go through a VPN…

    # ---- modules/home-manager/apps/rclone ------------------------------
    # programs.rclone.sections = [ ];                     # The sections of rclone.conf: each account, and each group's union
    #   each entry has:
    #     plainPass = false;                              # Its pass is plain (from the vault), and obscured when copied into place
    #     settings = …;                                   # The remote's settings (type, user, pass, …), each written as key = value
    #     title = …;                                      # The remote's name, the section's [title]

    # ---- modules/home-manager/apps/rmpc --------------------------------
    # programs.rmpc.address = "";                         # The address of host, the machine that runs MPD: its Tailscale address
    # programs.rmpc.host = "";                            # The machine that runs MPD, by its name; its address is address
    # programs.rmpc.port = 6600;                          # Port the MPD listens on

    # ---- modules/home-manager/apps/tmux --------------------------------
    # programs.tmux.restorePrograms = [ … ];              # Programs started again in their pane when sessions are restored
    # programs.tmux.saveIntervalMinutes = 1;              # Minutes between automatic saves of every tmux session

    # ---- modules/home-manager/apps/todoman -----------------------------
    # programs.todoman.cachePath = …;                     # Where todoman keeps its task cache (an SQLite file)
    # programs.todoman.calendarPath = <vdirsyncer's calendarPath when the vdirsyncer app is imported, otherwise "${config.xdg.dataHome}/calendars">;  # Folder todoman reads tasks from
    # programs.todoman.dateFormat = "%Y-%m-%d";           # How dates are shown, as a strftime format
    # programs.todoman.defaultCommand = "list";           # What todo does when run with no subcommand
    # programs.todoman.defaultList = "main";              # The list new tasks go to when no list is named
    # programs.todoman.humanize = false;                  # Show due dates as "in 3 days" instead of a fixed date
    # programs.todoman.timeFormat = "%H:%M";              # How times are shown, as a strftime format

    # ---- modules/home-manager/apps/vdirsyncer --------------------------
    # programs.vdirsyncer.calendarPath = …;               # Local folder the calendars are synced into
    # programs.vdirsyncer.nextcloudPassword = null;       # Nextcloud app password, written in plaintext into the Nix store
    # programs.vdirsyncer.nextcloudUrl = …;               # The Nextcloud CalDAV address, ending in /remote.php/dav/
    # programs.vdirsyncer.nextcloudUser = "";             # Nextcloud user name to log in as
    # programs.vdirsyncer.statePath = …;                  # Where vdirsyncer keeps its sync state between runs

    # ---- modules/home-manager/apps/zen ---------------------------------
    # programs.zen.package = <Zen from the zen-browser flake input; with fct's browser part on, the build that installs fct's add-on>;  # The Zen build to install; a host may set its own copy

    # ---- modules/home-manager/services/mpd-mpris -----------------------
    # services.mpd-mpris.address = …;                     # The address of host, the machine that runs the MPD: its Tailscale address
    # services.mpd-mpris.host = …;                        # The machine that runs the MPD, by its name: the one this machine must be…
    # services.mpd-mpris.port = 6600;                     # Port the remote MPD listens on

    # ---- modules/home-manager/desktop/main -----------------------------
    # Hyprland starts by default. After logout press F3 for Umbriel or Niri.
    # All three use these screen scales and Super+0 for the external display.
    # Hyprland and Umbriel use Super+Ctrl+J/K for the previous/next workspace.
    # In Niri, Super+Ctrl+H/L changes workspaces and Super+Ctrl+J/K changes columns.
    # Super+Delete force-stops the busiest CPU process. Add Shift for resident RAM.
    # Preview with emergency-interrupt cpu --dry-run or emergency-interrupt memory --dry-run.
    # programs.desktop.monitors = { "eDP-1" = 1.6; "DP-2" = 1; "*" = 1.6; };
    # programs.desktop.primaryMonitor = "eDP-1";
    # programs.desktop.workspaces."10" = "DP-2";
    # programs.desktop.monitors = { };                     # Display scales by connector name, with * for other screens
    # programs.desktop.phone.address = …;                 # The phone's Tailscale address
    # programs.desktop.phone.sshPort = …;                 # The port the phone's SSH server listens on
    # programs.desktop.phone.user = …;                    # Phone login for Shift + Volume over SSH
    # programs.desktop.primaryMonitor = null;               # Screen to focus at login and place at the origin
    # programs.desktop.touchpadDevice = "asue1209:00-04f3:319f-touchpad";  # Hyprland touchpad name from hyprctl devices for the touchpad key
    # programs.desktop.workspaces = { };                   # Screen names for numbered workspaces, from 1 through 10
  };

  # The NixOS release first installed on this machine. Never change it.
  system.stateVersion = "25.05";
}
