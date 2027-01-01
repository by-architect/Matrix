# TEMPLATE — the starting point for a new system service (runs as root).
#
# How to use it:
#   1. Copy to modules/system/services/<name>/default.nix.
#   2. Replace <name>, write the job in `runner`, and keep what applies.
#   3. Import it in the hosts that want it:
#        imports = [ ../../modules/system/services/<name> ];
#      An imported service is on. A host sets only what it changes:
#        services.<name>.interval = "15min";
#
# Example: imports = [ ../../modules/system/services/test-vm ];
#          services.test-vm.user = user;
# No guest starts until requested. Each shell reserves its own guest.
# In Matrix, import ../../matrix/system/matrix-test to include the client.
# On a graphical host, matrix-test view --pick opens a desktop in the background.
# Use matrix-test view --pick --log to see viewer logs in the terminal.
# Test desktops allow passwordless administration inside the guest.
#
# Nothing imports this file, so it cannot switch on by accident. At the end:
# every option of every existing system service.
#
# A system service is for work a user cannot do (writing under /mnt, reading
# system files, a privileged socket). Per-user work without privileges goes
# in modules/home-manager/services instead — same shape, user units.
#
# Rules every system service follows:
#   - No `enable`: importing the service turns it on, and it imports what it
#     needs itself, so one import is always enough. Another module it only
#     works with when present is checked with `config.services ? <other>`.
#   - Options live at services.<name>. Never declare one NixOS already has
#     there (the build stops with "already declared"): pick a name NixOS
#     does not use (snapcast, not snapserver).
#   - Anything a host may change is an option with a default.
#   - No helper files: a service uses nothing from matrix/helpers. What it
#     needs from outside (the main user, an address, the machines) is an
#     option the host file sets, working it out with a helper when it must:
#       services.<name>.user = user;
#   - A secret (a password, a token, a key) is an option of its own, never
#     written in the file: no default (or an empty one the service checks),
#     and the host file sets it from the vault:
#       services.<name>.token = vault."<item>".key;
#   - A timer-driven oneshot sets restartIfChanged = false: nixos-rebuild
#     waits for oneshots, so without it a rebuild hangs until the run ends.
#   - Anything that writes to a removable drive checks it is mounted first:
#     an absent drive looks like an empty folder, and the data lands on the
#     root disk instead.
#   - Shell tools are a plain pkgs.writeShellApplication: shellcheck checks
#     it at build time, and it runs with errexit, nounset and pipefail, so
#     guard a command whose failure you handle:  STATUS=0; OUT="$(cmd)" || STATUS=$?
#     Only its runtimeInputs are on PATH. It answers -h/--help itself and
#     prints plain lines, no colors: what a service prints goes to the
#     journal (journalctl -t matrix-<name>, matrix log).
{ config, pkgs, lib, ... }:

let
  cfg = config.services.<name>;

  runner = pkgs.writeShellApplication {
    name = "<name>-run";                                 # the command's name
    runtimeInputs = with pkgs; [ coreutils util-linux ]; # programs the script calls (util-linux: mountpoint)
    # The module's values first, as shell variables (a value written straight
    # into a test, [ -n "/mnt/x" ], fails shellcheck), then the script.
    text = ''
      REQUIRE_MOUNT=${lib.escapeShellArg cfg.requireMount}

      if [ "''${1:-}" = -h ] || [ "''${1:-}" = --help ]; then
        echo "<name>-run — one <name> run (the matrix-<name> service starts it)."
        exit 0
      fi

      # One plain line per step: status, then what happened.
      log() { printf '%s: %s\n' "$1" "$2"; }

      if [ -n "$REQUIRE_MOUNT" ] && ! mountpoint -q "$REQUIRE_MOUNT"; then
        log fail "$REQUIRE_MOUNT is not mounted; refusing to run" >&2
        exit 1
      fi

      log started "beginning"
      # ... the actual work ...
      log success "done"
    '';
  };
in
{
  options.services.<name> = {
    user = lib.mkOption {                       # whose its folders are: no default, the host names it
      type = lib.types.str;
      description = "The user <name>'s folders belong to: the machine's main user. Set it in the host file.";
    };

    interval = lib.mkOption {                   # how often it runs
      type = lib.types.str;
      default = "1h";
      description = "How often to run, as a systemd time span.";
    };

    requireMount = lib.mkOption {               # refuse to run without this drive
      type = lib.types.str;
      default = "";
      example = "/mnt/backup-drive";
      description = ''
        A drive that must be mounted before this runs.

        Set it whenever the service writes to a removable or external drive:
        an absent drive looks like an empty folder, so the work would land on
        the root disk instead.
      '';
    };

    dataPath = lib.mkOption {                   # where it keeps its state
      type = lib.types.str;
      default = "/var/lib/<name>";
      description = "Where this service keeps its state.";
    };

    token = lib.mkOption {                      # a secret: no default, the host sets it from the vault
      type = lib.types.str;
      description = "The token <name> logs in with. Private: set it in the host file from the vault.";
    };
  };

  config = {
    # `- - - -` instead of an owner where a daemon sets its own: tmpfiles
    # re-applies at every switch and would fight it.
    systemd.tmpfiles.rules = [
      "d ${cfg.dataPath} 0750 ${cfg.user} users -"
    ];

    systemd.services.matrix-<name> = {
      description = "<Name>";
      restartIfChanged = false;                    # a timer starts it, not the rebuild
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${runner}/bin/<name>-run";
        SyslogIdentifier = "matrix-<name>";         # read with journalctl -t matrix-<name>
        Restart = "on-failure";
        RestartSec = "5m";
      };
    };

    systemd.timers.matrix-<name> = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.interval;
        Persistent = true;                          # catch up a run missed while off
      };
    };
  };
}

# ==== BEGIN GENERATED OPTION LIST (scripts/gen-template.sh) ====
#
# Every system service (modules/system/services, mounts, rules) and its settings, with their defaults and what they do.
# A module is on once a host imports it (the path in its header); a setting
# is written in that host only to change it. templates/TEMPLATE.nix shows them
# all in place.
#
# ---- modules/system/mounts/cloud.nix -----------------------------------
# Each cloud account, or group of accounts, as one folder under /mnt
# services.cloud-mounts.disks = [ ];                      # The sections to mount, each at /mnt/cloud-<title>
# services.cloud-mounts.sections = [ ];                   # The mounts' rclone.conf sections: each account, and each group's union
#   each entry has:
#     plainPass = false;                                  # Its pass is plain (from the vault), and obscured when copied into place
#     settings = …;                                       # The remote's settings (type, user, pass, …), each written as key = value
#     title = …;                                          # The remote's name, the section's [title]
# services.cloud-mounts.user = …;                         # The user the files on the disks belong to: the machine's main user
#
# ---- modules/system/rules/sudo-rules.nix -------------------------------
# Lets the main user run chosen commands with sudo, no password
# services.sudo.rules = [ ];                              # Names of the sets (from sets) that need no sudo password
# services.sudo.sets = { };                               # Named sets of commands that rules can pick, each a list of commands
# services.sudo.user = …;                                 # The main user, who may run the chosen commands with no password
#
# ---- modules/system/services/dpi-proxy ---------------------------------
# A local proxy that gets blocked sites past the provider's filter,
# services.dpi-proxy.listen = "127.0.0.1";                # Address the proxy listens on. 127.0.0.1 is this machine's own programs only
# services.dpi-proxy.method = [ "--tlsrec" "1+s" ];       # How byedpi gets the site name past the filter (its options). --tlsrec 1+s…
# services.dpi-proxy.package = pkgs.byedpi;               # The byedpi package to use
# services.dpi-proxy.port = 1080;                         # Port of the SOCKS5 proxy
#
# ---- modules/system/services/snapcast ----------------------------------
# Sends this machine's sound to the other machines, and plays theirs (`matrix voice`)
# services.snapcast.awaySink = "matrix-voice";            # Name of the speakerless output that is the default while matrix voice…
# services.snapcast.bufferMs = 1000;                      # End-to-end buffer, in milliseconds
# services.snapcast.codec = "flac";                       # Audio codec on the network
# services.snapcast.control.enable = true;                # Open the control port (JSON-RPC)
# services.snapcast.control.port = 1705;                  # Control port
# services.snapcast.http.enable = false;                  # Serve the Snapweb browser client and the HTTP JSON-RPC
# services.snapcast.http.port = 1780;                     # HTTP port
# services.snapcast.ignorePlayers = [ "mpd" ];            # Media players matrix voice pause leaves alone here, by their MPRIS name…
# services.snapcast.interfaces = [ "tailscale0" ];        # Interfaces to open the ports on
# services.snapcast.ip = "::";                            # Address to listen on, for the audio, control and HTTP ports alike
# services.snapcast.latency = "100ms";                    # PipeWire capture latency for the source, as a pw-record time span
# services.snapcast.localNetworks = [ ];                  # Networks (NetworkManager connection names, as nmcli connection lists them)…
# services.snapcast.pipe = "/run/snapcast/${stream}";     # The named pipe the source writes and snapserver reads
# services.snapcast.port = 1704;                          # Audio port clients connect to
# services.snapcast.sampleFormat = "48000:16:2";          # Audio format as rate:bits:channels, for capture and stream
# services.snapcast.speaker.latency = 0;                  # Milliseconds this machine's speakers lag behind, for snapclient to make up…
# services.snapcast.speaker.output = "";                  # The PipeWire output another machine's sound plays on here
# services.snapcast.stream = "desktop";                   # Stream name, which is what a client shows in its stream list
# services.snapcast.target = "";                          # A specific PipeWire node to capture
# services.snapcast.user = …;                             # Whose sound is streamed: the machine's main user
#
# ---- modules/system/services/test-vm -----------------------------------
# A pool of NixOS guests reserved on request by individual shells
# services.test-vm.cores = 2;                             # Virtual CPU cores per guest
# services.test-vm.diskSize = 65536;                      # Maximum size of each sparse guest disk in MiB
# services.test-vm.maxGuests = 4;                         # Maximum running VMs on this host, including both network nodes
# services.test-vm.memorySize = 4096;                     # Guest memory in MiB
# services.test-vm.peers = { };                           # Other hosts that accept test reservations over SSH
# services.test-vm.user = …;                              # Local user with root access to the test guests
#
# ==== END GENERATED OPTION LIST ====
