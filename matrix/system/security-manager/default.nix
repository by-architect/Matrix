# security-manager — watches this machine and its network, and logs events.
#
# How it works:
#   1. Five watchers run as system services and log each event:
#        build           a new NixOS generation was switched to
#        boot            each start of this machine and each wake from sleep
#                        (alerts), and how each past boot ended
#        network-device  every device arp-scan finds on the local network
#        password        every wrong password typed here, by any program:
#                        lock screen, sudo, su, polkit, login screen, SSH
#        access          an SSH login that is not one of your machines with
#                        one of your keys (or as root, or with a password),
#                        sudo refused, a user account or group changed
#   2. The network-device watcher also keeps a list of every device it has
#      seen (mac, address, wifi, how often), one file per host in stateDir.
#   3. The journal watchers (boot, password, access) follow the journal live
#      and keep their place in it (/var/lib/matrix-security-manager), so what
#      happened while one was restarting, or at boot before it started, is
#      still written, once. Their alerts are what the "Matrix" room
#      (modules/server/synapse/matrix.nix) notifies at once, every time.
#   4. `matrix security network` shows and names those devices, and keeps
#      which Wi-Fi networks you trust (`network trust`): `matrix monitor`
#      shows a machine on any other one in red while no VPN or Tor is on;
#      `matrix log boot` (or build, network-device, password, access) shows
#      the events (the phone's starts and wrong PINs come from
#      modules/android/services/boot-watch and password-watch); notify.enable
#      pops up every machine's alerts on this desktop.
#   5. `matrix security shield` shows how exposed this host is: firewall,
#      open ports, SSH logins, who was turned away at which ports (`shield
#      knock`; the firewall's record of them is switched on here), sessions, sudo, the VPN (`shield vpn`) and Tor (`shield
#      tor`); `shield system` how safe the machine itself is (disk
#      encryption, Secure Boot, how old its system is, a reboot it waits for,
#      passwordless sudo, accounts, the antivirus); `shield packages` the
#      packages with a known security problem and no fix yet.
#
# Use it:      import it in a host: imports = [ …/matrix/system/security-manager ];
{ config, pkgs, lib, ... }:

let
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
  cfg = config.services.security-manager;
  currentHost = config.networking.hostName;
  # Who this machine belongs to, from the option every host sets.
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;   # every machine's address; net.self is this one
  # The main user, from this machine's vault note host-<name>.
  userConfig = { userName = net.self.user; homeDirectory = net.self.home; };

  # Every watcher shares one event emitter. The per-type payload arrives as
  # `--arg key value` pairs and becomes the "k=v k=v" summary log_output
  # prints in parentheses.
  mkSecurity-managerEventFn = type: ''
    security-manager_event() {
      local status="$1"; shift
      local data=""
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --arg)
            data="''${data:+$data }$2=$3"
            shift 3
            ;;
          *) shift ;;
        esac
      done
      log_output --journal --tag "matrix-security-manager-${type}" \
        --service security-manager --command "${type}" --status "$status" --data "$data"
    }
  '';

  mkServiceName = name: "matrix-security-manager-${name}-watch";

  # The trusted Wi-Fi networks, after the host's name in stateDir.
  wifiSuffix = "-network_trusted_wifi.json";

  # Where the journal watchers keep their place in the journal, and what the
  # boot watcher wrote last. /var/lib, not the user's home: only root writes
  # it, and it must outlive a reboot.
  stateDirName = "matrix-security-manager";
  watcherStateDir = "/var/lib/${stateDirName}";

  # SyslogIdentifier is what every log selector keys on. It has to be set
  # explicitly: journalctl's -u only matches *system* units, so a selector
  # built on unit names cannot see user units, while -t matches the field on
  # the record either way — and it excludes systemd's own "Starting …"
  # chatter, which carries a different identifier.
  mkWatcher = name: script: {
    name = mkServiceName name;
    value = {
      description = "security-manager watcher: ${name}";
      wantedBy = [ "multi-user.target" ];
      after = [ "network.target" ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${script}/bin/${mkServiceName name}";
        SyslogIdentifier = "matrix-security-manager-${name}";
        StateDirectory = stateDirName;
        StateDirectoryMode = "0700";
        Restart = "on-failure";
        RestartSec = cfg.retryDelay;
        StartLimitBurst = 0; # never give up — security watchers must always come back
      };
    };
  };

  # A watcher that follows the journal (./follow-lib.nix) and whose script is
  # a file of its own (./<name>-watch-script.nix).
  mkJournalWatcher = name: preamble: printer.mkApp {
    name = mkServiceName name;
    description = "security-manager watcher: ${name}.";
    runtimeInputs = with pkgs; [ systemd jq coreutils gnugrep gawk gnused ];
    preamble = ''
      MATRIX_LOG_HOST="${currentHost}"
      MATRIX_LOG_FILE="${cfg.logPath}"
      STATE_DIR="${watcherStateDir}"
    '' + preamble;
    extraLibs = [ (import ./follow-lib.nix { }) ];
    text = import (./. + "/${name}-watch-script.nix") { };
  };

  buildWatchScript = printer.mkApp {
    name = "matrix-security-manager-build-watch";
    description = "security-manager watcher: build.";
    runtimeInputs = with pkgs; [ systemd jq coreutils gnugrep gawk gnused iproute2 iw ];
    preamble = ''
      MATRIX_LOG_HOST="${currentHost}"
      MATRIX_LOG_FILE="${cfg.logPath}"
    '';
    text = ''
    set -uo pipefail
    ${mkSecurity-managerEventFn "build"}

    LAST_GEN=""
    while true; do
      LINK="$(readlink /nix/var/nix/profiles/system 2>/dev/null || true)"
      if [ -n "$LINK" ]; then
        GEN="$(echo "$LINK" | ${pkgs.gnugrep}/bin/grep -oP 'system-\K[0-9]+(?=-link)' || true)"
        TARGET="$(readlink -f /nix/var/nix/profiles/system 2>/dev/null || true)"
        VERSION="$(echo "$TARGET" | ${pkgs.gnugrep}/bin/grep -oP 'nixos-system-[^-]+-\K[0-9.]+\.[0-9]{8}\.[a-f0-9]+' || true)"
        if [ -n "$GEN" ] && [ "$GEN" != "$LAST_GEN" ]; then
          if [ -n "$LAST_GEN" ]; then
            security-manager_event success --arg generation "$GEN" --arg version "''${VERSION:-unknown}"
          fi
          LAST_GEN="$GEN"
        fi
      fi
      sleep 30
    done
    '';
  };

  # Each start of this machine and each wake from sleep, and how each boot
  # ended: ./boot-watch-script.nix.
  bootWatchScript = mkJournalWatcher "boot" ''
    BOOT_BACKFILL=${toString cfg.bootBackfill}
  '';

  networkDeviceWatchScript = printer.mkApp {
    name = "matrix-security-manager-network-device-watch";
    description = "security-manager watcher: network-device.";
    runtimeInputs = with pkgs; [ systemd jq coreutils gnugrep gawk gnused iproute2 iw ];
    preamble = ''
      MATRIX_LOG_HOST="${currentHost}"
      MATRIX_LOG_FILE="${cfg.logPath}"
    '';
    text = ''
    set -uo pipefail
    # Create the state files before anything reads them, and repair them if
    # they are there but unparseable — see ensure_json in printer-helper-lib
    # for why existence is the wrong check.
    ensure_json "${cfg.namesPath}" '{}' 0664 "${cfg.user}:users"
    ensure_json "${cfg.statePath}" '{}' 0664 "${cfg.user}:users"
    ${mkSecurity-managerEventFn "network-device"}

    # The running inventory `matrix security network list` reads: first/last
    # seen, a join count, and the addresses it has had, per MAC. Kept as state
    # rather than derived from the log, because the log now lives in the
    # journal under its own retention and a total cannot be rebuilt from a
    # window of it.
    record_seen() {
      local mac="$1" ip="$2" host="$3" ssid="$4" now tmp
      now="$(date -Iseconds)"
      # Re-checked every scan, not just at start: if the file is deleted or
      # truncated while the watcher runs — a bad sync, a stray rm — jq would
      # otherwise read nothing and write nothing back, and the inventory would
      # stay empty for as long as the watcher kept running, silently.
      ensure_json "${cfg.statePath}" '{}' 0664 "${cfg.user}:users" || return 0
      tmp="$(mktemp)"
      # Per-SSID counts as well as the total: "seen 40 times" is much less
      # useful than "40 times here, 3 times at the office" when the question
      # is whether a device belongs on this network.
      #
      # The address it had this time, and the last few it has had, newest
      # first: DHCP moves a device now and then, and "which device was
      # 192.168.1.40 yesterday" is worth being able to answer.
      if ${pkgs.jq}/bin/jq -c \
        --arg mac "$mac" --arg ip "$ip" --arg host "$host" --arg ssid "$ssid" --arg now "$now" \
        '.[$mac] = {
           first_seen: (.[$mac].first_seen // $now),
           last_seen: $now,
           joins: ((.[$mac].joins // 0) + 1),
           host: $host,
           last_ssid: $ssid,
           ssids: ((.[$mac].ssids // {}) | .[$ssid] = ((.[$ssid] // 0) + 1)),
           last_ip: $ip,
           ips: ([$ip] + ((.[$mac].ips // []) - [$ip]))[:5]
         }' "${cfg.statePath}" > "$tmp" 2>/dev/null; then
        # mktemp creates 0600 and mv preserves the mode, so without this the
        # inventory ends up root-only and `matrix security network list` —
        # which runs as an ordinary user — reads nothing and reports an empty table
        # while the watcher is happily recording. It is a list of MAC
        # addresses on your own LAN, not a secret.
        chmod 0664 "$tmp"
        chown ${cfg.user}:users "$tmp" 2>/dev/null || true
        mv "$tmp" "${cfg.statePath}"
      else
        rm -f "$tmp"
      fi
    }


    # Inventories written before addresses were recorded have none. This
    # watcher's own log has them — one event per device per scan, carrying
    # "ip=… mac=…" — so the newest addresses of every device it lists are
    # filled in from there, once per host (the marker file says it is done).
    # Streamed through jq rather than read whole — the log is tens of MB —
    # and line by line, so one damaged line is skipped, not fatal.
    BACKFILL_MARK="${cfg.stateDir}/.${currentHost}-addresses-filled"
    if [ ! -e "$BACKFILL_MARK" ] && [ -r "${cfg.logPath}" ]; then
      ADDRESSES="$(${pkgs.jq}/bin/jq -n -R -c '
        reduce (inputs | fromjson? | select(.command == "network-device") | (.data // "")
                | capture("ip=(?<ip>[^ ]+) mac=(?<mac>[^ ]+)")) as $e
          ({}; .[$e.mac] = ([$e.ip] + ((.[$e.mac] // []) - [$e.ip]))[:5])
      ' "${cfg.logPath}" 2>/dev/null || true)"
      tmp="$(mktemp)"
      if [ -n "$ADDRESSES" ] && ${pkgs.jq}/bin/jq -c --argjson seen "$ADDRESSES" '
          with_entries(
            if (.value.last_ip // "") == "" and $seen[.key] != null
            then .value += { last_ip: $seen[.key][0], ips: $seen[.key] }
            else . end)
        ' "${cfg.statePath}" > "$tmp" 2>/dev/null; then
        chmod 0664 "$tmp"
        chown ${cfg.user}:users "$tmp" 2>/dev/null || true
        mv "$tmp" "${cfg.statePath}"
        : > "$BACKFILL_MARK"
      else
        rm -f "$tmp"
      fi
    fi

    # `sleep`(1) only understands s/m/h/d suffixes, not systemd-style
    # "min"/"hour"/"day" — the Nix option keeps the friendlier systemd form
    # (default "5min") since that's the convention every other interval in
    # this repo uses (see sync-backup-manager's interval option), so normalize it here.
    SCAN_INTERVAL="$(echo "${cfg.networkScanInterval}" | ${pkgs.gnused}/bin/sed -E 's/mins?$/m/; s/hours?$/h/; s/days?$/d/; s/secs?$/s/')"

    while true; do
      IFACE="$(${pkgs.iproute2}/bin/ip route show default 2>/dev/null | ${pkgs.gawk}/bin/awk '{print $5; exit}')"
      SSID="$(${pkgs.iw}/bin/iw dev "''${IFACE:-}" link 2>/dev/null | ${pkgs.gnugrep}/bin/grep -oP '(?<=SSID: ).*' || true)"

      if [ -n "''${IFACE:-}" ]; then
        SCAN_OUT="$(/run/wrappers/bin/arp-scan --interface="$IFACE" --localnet 2>/dev/null || true)"
        if [ -n "$SCAN_OUT" ]; then
          echo "$SCAN_OUT" | ${pkgs.gnugrep}/bin/grep -oP '^\S+\s+\S+' | while read -r IP MAC; do
            case "$IP" in *.*.*.*) ;; *) continue ;; esac
            record_seen "$MAC" "$IP" "${currentHost}" "''${SSID:-unknown}"
            security-manager_event success \
              --arg ip "$IP" --arg mac "$MAC" --arg interface "''${IFACE:-unknown}" \
              --arg ssid "''${SSID:-unknown}"
          done
        fi
      fi
      # Errors above (missing interface, scan failure, no wifi) are swallowed
      # via `|| true` / empty-output checks — never logged as events, never
      # fatal to this loop.
      sleep "$SCAN_INTERVAL"
    done
    '';
  };
  # Host discovery: only hosts this flake actually builds, so the device
  # inventory can be read from each of them over SSH.
  machines = import ../../helpers/machines.nix { };
  # Every machine's data, from its vault note host-<name> (../../helpers/host-data.nix).
  hostData = import ../../helpers/host-data.nix { };
  # This machine and the ones it may reach (its
  # matrix.machine.access), never one on the open internet ("public": true, like
  # osiris): only the trusted ones, as network-helper's `hosts` lists them,
  # are asked.
  watched = name: (name == config.networking.hostName && net.hosts ? ${name}) || net.reachable ? ${name};
  watchedHosts = builtins.filter watched (builtins.attrNames hostData);

  readDevice = name:
    let deviceConfig = hostData.${name};
    in {
      inherit (deviceConfig) hostName ssh;
      userName = deviceConfig.user.name;
    };

  allHosts = map readDevice (builtins.filter (hn: machines.${hn}.system != "android") watchedHosts);

  hostsJson = pkgs.writeText "security-manager-hosts.json" (builtins.toJSON allHosts);

  # Every device with a vault note, the phone included: `compare` gives
  # each one a column, and asks the ones that are not NixOS hosts only
  # whether SSH answers.
  devicesJson = pkgs.writeText "security-manager-devices.json"
    (builtins.toJSON (map readDevice watchedHosts));

  # Every wrong password typed on this machine, whichever program asked for
  # it: ./password-watch-script.nix.
  passwordWatchScript = mkJournalWatcher "password" "";

  # An SSH login that is not one of your machines with one of your keys,
  # sudo refused, an account changed: ./access-watch-script.nix. It compares
  # each SSH login with two lists made here.
  #
  # The addresses a login may come from: the tailnet address of every machine
  # that may reach this one (matrix.machine.access; by its
  # name, for the message: a test phone's is not one of them, so a login from
  # it is a stranger's), this machine itself, and what
  # matrix/system/ssh.nix lets in besides (an address or a range).
  sshExtra = lib.optionals (config.services ? ssh) config.services.ssh.extraAllowedAddresses;
  knownAddresses = pkgs.writeText "security-manager-known-addresses.json" (builtins.toJSON {
    names = lib.mapAttrs' (name: h: lib.nameValuePair h.ip name)
      (net.reachedBy // lib.optionalAttrs (net.hosts ? ${config.networking.hostName}) {
        ${config.networking.hostName} = net.hosts.${config.networking.hostName};
      })
      // lib.genAttrs (lib.filter (a: !(lib.hasInfix "/" a)) sshExtra) (_: "an allowed address")
      // { "127.0.0.1" = "this machine"; "::1" = "this machine"; };
    ranges = lib.filter (lib.hasInfix "/") sshExtra;
  });

  # The keys a login may use: the SHA256 fingerprint of every key this build
  # lets the user in with (ssh.main.authorized_keys, the agent's restricted
  # key, any other module's), as sshd writes it in "Accepted publickey …".
  # The user's ~/.ssh/authorized_keys is the same list (home-manager's ssh
  # copies ssh.main.authorized_keys there), so a key found in neither was put
  # there by hand. An empty list (no keys declared) checks no keys.
  declaredKeys = (config.users.users.${cfg.user} or { }).openssh.authorizedKeys
    or { keys = [ ]; keyFiles = [ ]; };
  knownKeys = pkgs.runCommand "security-manager-known-keys" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    cat ${pkgs.writeText "declared-keys" (lib.concatStringsSep "\n" declaredKeys.keys + "\n")} \
      ${lib.concatMapStringsSep " " toString declaredKeys.keyFiles} > keys
    ssh-keygen -lf keys > fingerprints 2> /dev/null || true
    awk '$2 ~ /^SHA256:/ { print $2 }' fingerprints > $out
  '';

  accessWatchScript = mkJournalWatcher "access" ''
    KNOWN_ADDRESSES="${knownAddresses}"
    KNOWN_KEYS="${knownKeys}"
  '';

  availableWatchers = {
    build = buildWatchScript;
    boot = bootWatchScript;
    network-device = networkDeviceWatchScript;
    password = passwordWatchScript;
    access = accessWatchScript;
  };

  # --- shield: what this host declared about its own exposure ---------------
  #
  # Baked at build time for `matrix security shield`. The running system can
  # be asked only part of this without root — the firewall's live rules and
  # `sshd -T` both need it — while the declaration is right here, and it is
  # what every rebuild puts back. The shield compares it with what is actually
  # listening and running.
  firewall = config.networking.firewall;
  openings = rules: {
    inherit (rules) allowedTCPPorts allowedUDPPorts allowedTCPPortRanges allowedUDPPortRanges;
  };
  shieldJson = pkgs.writeText "security-manager-shield.json" (builtins.toJSON {
    firewall = openings firewall // {
      inherit (firewall) enable trustedInterfaces;
      logRefused = firewall.enable && firewall.logRefusedConnections;
      # NixOS's firewall is one unit or the other, depending on the backend.
      unit = if config.networking.nftables.enable then "nftables.service" else "firewall.service";
      # Openings for one interface only (networking.firewall.interfaces).
      interfaces = lib.mapAttrs (_: openings) firewall.interfaces;
    };
    ssh = {
      inherit (config.services.openssh) enable ports;
      passwordLogin = config.services.openssh.settings.PasswordAuthentication;
      rootLogin = config.services.openssh.settings.PermitRootLogin;
    };
    tailscale = config.services.tailscale.enable;
    auditd = config.security.auditd.enable;
    # `or`: the smoke tests build this module without the rest of the repo.
    fctWatch = config.services ? fct-watch;
    clamav = config.services.clamav.daemon.enable;
    docker = config.virtualisation.docker.enable;
    # matrix/system/tailscale.nix's tailnetOnly drops what Docker publishes
    # unless it comes over the tailnet or from a container.
    dockerTailnetOnly = config.virtualisation.docker.enable && (config.programs.tailscale.tailnetOnly or false);
    # Ports containers publish skip the firewall, so they are listed too.
    containers = lib.mapAttrsToList (name: c: { inherit name; inherit (c) ports; })
      config.virtualisation.oci-containers.containers;
    watchers = map mkServiceName cfg.watchers;
  });

  # The VPN and Tor commands, reached as `matrix security shield vpn` and
  # `… shield tor`. Their help is declared once, in their modules, and shown
  # here as topics of their own; on a host without one the topic says so.
  missingTopic = name: what: module: {
    inherit name;
    description = "${what} is not set up on this host.";
    usage = "matrix security shield ${name} <command>";
    help = [{
      section = "Notes";
      items = [{ action = "set it up"; desc = "import ${module} in the host"; }];
    }];
  };
  vpnEnabled = config.programs ? matrix-vpn;
  openvpn = if vpnEnabled then "${config.programs.matrix-vpn.package}/bin/matrix-vpn" else "";
  protonHelp = {
    description = "Proton WireGuard protects untrusted Wi-Fi automatically. Choose the vault item with proton-key-vault in matrix config <host> matrix/system/security-manager.";
    usage = "matrix security shield vpn <command>";
    help = [{
      section = "Proton VPN";
      items = [
        { action = "connect"; desc = "Use Proton even on a trusted network until disconnect or reboot"; }
        { action = "disconnect"; desc = "Stop the VPN. With auto-connect on, direct access on untrusted Wi-Fi stays blocked"; }
        { action = "autoconnect on|off|default"; desc = "Protect untrusted Wi-Fi, allow direct traffic, or restore the host default"; }
        { action = "status [--json]"; desc = "Show connection state and explain missing or invalid WireGuard settings"; }
      ];
    }] ++ lib.optionals vpnEnabled config.programs.matrix-vpn.help.help;
  };
  proton = import ./proton-cli.nix { inherit printer pkgs lib openvpn; help = protonHelp; };
  vpnCli = if cfg.proton-key-vault != null then "${proton}/bin/matrix-proton" else openvpn;
  vpnTopic =
    if cfg.proton-key-vault != null then protonHelp // { name = "vpn"; }
    else if vpnEnabled then config.programs.matrix-vpn.help // { name = "vpn"; }
    else missingTopic "vpn" "The VPN (OpenVPN)" "matrix/system/openvpn";
  torEnabled = config.programs ? matrix-tor;
  torCli = if torEnabled then "${config.programs.matrix-tor.package}/bin/matrix-tor" else "";
  torTopic =
    if torEnabled then config.programs.matrix-tor.help // { name = "tor"; }
    else missingTopic "tor" "Tor" "matrix/system/tor";

  tailscaleBin =
    if config.services.tailscale.enable then "${config.services.tailscale.package}/bin/tailscale" else "";

  # The copy matrix-logger keeps of the login journal, for a user who cannot
  # read sshd's records directly: `shield login` falls back to it. A target
  # with no path of its own is <logger directory>/<name>.json, as matrix-logger
  # resolves it.
  matrixCfg = config.services.matrix or { };
  loginLog =
    lib.findFirst (entry: entry.name == "login") null
      ((matrixCfg.logPaths or [ ])
        ++ lib.optionals (matrixCfg.logger.enable or false) (matrixCfg.logger.targets or [ ]));
  loginLogFile =
    if loginLog == null then ""
    else if (loginLog.path or null) != null then loginLog.path
    else "${matrixCfg.logger.directory}/login.json";

  # --- the help tree ----------------------------------------------------------
  networkTopic = {
    name = "network";
    description = "Every device the network-device watcher has seen, on every host.";
    usage = "matrix security network <command>";
    help = [
      {
        section = "Commands";
        items = [
          { action = "list"; desc = "Every device: mac, name, address, wifi, first and last seen, how often"; }
          { action = "list <filter>"; desc = "Only devices whose mac, address, name or wifi contains <filter>"; }
          { action = "rename"; desc = "Pick a device from a list (named ones too), then name it"; }
          { action = "rename <mac>"; desc = "Name that device; asks for the name, offering the current one"; }
          { action = "rename <mac> <name>"; desc = "Name it in one go; a name of - removes the name"; }
          { action = "wifi"; desc = "Every Wi-Fi the devices were seen on, and which ones you trust"; }
          { action = "trust [<wifi>]"; desc = "Trust a Wi-Fi: pick it from a list, or name it"; }
          { action = "untrust [<wifi>]"; desc = "Take that back"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--json"; desc = "list, wifi: the answer as one JSON array"; }
          { action = "--no-pager"; desc = "list: print the whole table instead of paging it through more"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "every host"; desc = "Each host keeps its own inventory and names; Syncthing brings the others here"; }
          { action = "names"; desc = "The newest rename of a mac wins, whichever host made it; so does the newest trust of a Wi-Fi"; }
          { action = "trust"; desc = "matrix monitor shows a machine in red on a Wi-Fi you do not trust while no VPN or Tor is on"; }
          { action = "hotspots"; desc = "A machine's own hotspot, named after it, is always trusted"; }
        ];
      }
    ];
  };

  shieldTopic = {
    name = "shield";
    description = "How exposed this host is, and who has tried to get in.";
    usage = "matrix security shield <command> [--json]";
    help = [
      {
        section = "Commands";
        items = [
          { action = "general"; desc = "One summary: firewall, open ports, SSH, logins, VPN, Tor, tailnet, watchers"; }
          { action = "system"; desc = "The machine itself: disk encryption, Secure Boot, system age, reboot, sudo, accounts, antivirus"; }
          { action = "packages"; desc = "Packages waiting for security fixes and fixes held back at the last check"; }
          { action = "port"; desc = "Every listening port: what it is bound to, and whether the firewall lets it in"; }
          { action = "login"; desc = "SSH login attempts by source: accepted, failed, unknown users, probes"; }
          { action = "knock"; desc = "Who was turned away by the firewall or the tailnet's rules, and at which ports"; }
          { action = "sessions"; desc = "Who is logged in to this host right now, and from where"; }
          { action = "sudo"; desc = "What was run as root, and what sudo refused"; }
          { action = "vpn <command>"; desc = if cfg.proton-key-vault != null then "Proton VPN connect, disconnect, autoconnect and status" else "OpenVPN: up <file.ovpn>, down, status and the rest"; }
          { action = "tor <command>"; desc = "Tor for everything: on, off, first, last, status and the rest"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--json"; desc = "Machine-readable output"; }
          { action = "--since <when>"; desc = "login, knock and sudo: how far back, as 7d, 24h or 2026-10-01 (default 7d)"; }
          { action = "--all"; desc = "port: also the UDP client sockets on temporary ports"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "firewall"; desc = "The NixOS firewall, this machine's ufw; its rules are read from the build"; }
          { action = "trusted"; desc = if firewall.trustedInterfaces == [ ]
              then "No interface is trusted: the firewall's rules apply on every one"
              else "${lib.concatStringsSep ", " firewall.trustedInterfaces} is trusted: everything listening there gets through"; }
          { action = "docker"; desc = "Ports Docker publishes skip the firewall; they are marked as open"; }
          { action = "this host"; desc = "Every machine side by side: matrix security compare; one in full: run it there"; }
        ];
      }
    ];
    topics = [ vpnTopic torTopic ];
  };
in
{
  imports = [ ./proton.nix ];

  options.services.security-manager = {
    # Read-only: set by this module, consumed by matrix. See the identical
    # option on sync-backup-manager for why the CLI is a package rather than
    # something matrix rebuilds.
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      internal = true;
      description = "The built CLI, dispatched to by `matrix security`.";
    };

    logPath = lib.mkOption {
      type = lib.types.str;
      default = "${userConfig.homeDirectory}/.local/share/matrix/${currentHost}-network_device_log.json";
      defaultText = lib.literalExpression ''"~/.local/share/matrix/<host>-network_device_log.json"'';
      description = ''
        File every watcher event is appended to, one JSON record per line.

        One file for all three watchers: each record names its watcher in its
        `command` field.
      '';
    };

    notify.enable = lib.mkOption {
      type = lib.types.bool;
      default = config.programs ? desktop;
      defaultText = lib.literalExpression "true on a host that imports the desktop";
      description = ''
        Pop up every security alert, from every machine, on this desktop.

        A machine that started or woke up (not this one: you are at it), a
        wrong password or PIN, an SSH login or account change that is not
        one of yours: `matrix log password boot access --watch --notify
        --alerts` as a user service. On by default where the desktop is
        imported.
      '';
    };

    watchers = lib.mkOption {
      type = lib.types.listOf (lib.types.enum (builtins.attrNames availableWatchers));
      default = builtins.attrNames availableWatchers;
      description = ''
        Which watchers to run.

        All of them by default. A host that cannot use one (no wireless
        interface, say) can drop it instead of leaving a unit failing in a loop.
      '';
    };

    networkScanInterval = lib.mkOption {
      type = lib.types.str;
      default = "5min";
      description = ''
        How often the network-device watcher scans the local network.

        A systemd-style time like "5min", "30s" or "1h"; it is turned into
        the form `sleep` understands before use.
      '';
    };

    bootBackfill = lib.mkOption {
      type = lib.types.int;
      default = 10;
      description = ''
        How many past boots to record on the watcher's first run.

        Without this, a machine that is rarely rebooted shows no boots at all
        until its next reboot. After that each boot's end is recorded once,
        at the next start.
      '';
    };

    retryDelay = lib.mkOption {
      type = lib.types.str;
      default = "10s";
      description = "How long to wait before restarting a watcher that failed.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = userConfig.userName;
      defaultText = lib.literalExpression "the host's main user";
      description = ''
        Who owns the watchers' state files.

        The watchers run as root (for arp-scan), but this user must be able to
        change the files without sudo, e.g. with
        `matrix security network rename`.
      '';
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "${userConfig.homeDirectory}/.local/share/matrix/security-manager";
      defaultText = lib.literalExpression ''"~/.local/share/matrix/security-manager"'';
      description = ''
        Where the device inventory lives.

        Under the user's home, not /var/lib, so it needs no sudo and Syncthing
        can share it: each host writes only its own
        `<host>-network_devices.json`.
      '';
    };

    statePath = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.stateDir}/${currentHost}-network_devices.json";
      defaultText = lib.literalExpression ''"<stateDir>/<host>-network_devices.json"'';
      description = ''
        This host's device inventory: first seen, last seen, join count.

        Kept as a file because a running total cannot be rebuilt from the
        journal, which only holds a window of events.
      '';
    };

    namesPath = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.stateDir}/${currentHost}-network_device_names.json";
      defaultText = lib.literalExpression ''"<stateDir>/<host>-network_device_names.json"'';
      description = ''
        Friendly names for MAC addresses.

        Set with `matrix security network rename <mac> <name>`.
      '';
    };
  };

  config = {
    # arp-scan needs raw-socket rights to scan without root. Declare this
    # wrapper only here: a second declaration (e.g. in sudo-rules.nix) merges
    # into "cap_net_raw+ep,cap_net_raw+ep", which suid-sgid-wrappers rejects.
    security.wrappers.arp-scan = {
      owner = "root";
      group = "root";
      capabilities = "cap_net_raw+ep";
      source = "${pkgs.arp-scan}/bin/arp-scan";
    };

    # A line in the kernel's log for each connection the firewall turns away:
    # what `shield knock` and the monitor's Outside list read. NixOS leaves it
    # off. A machine on the open internet is knocked at all day and is not
    # watched, so there it stays off.
    networking.firewall.logRefusedConnections = lib.mkDefault (!(net.self.public or false));

    # Owned by the user, group-writable: root writes into it, a person renames
    # a device in it, and neither needs the other's permission.
    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0775 ${cfg.user} users -"
    ];

    systemd.services = builtins.listToAttrs
      (map (name: mkWatcher name availableWatchers.${name}) cfg.watchers);

    # A desktop popup for every security alert, on every machine: `matrix
    # log` reads them all over SSH (the phone's from its files), as the
    # backup popups do. --alerts: a boot's end, an unknown fingerprint on the
    # phone and the like stay in `matrix log`.
    systemd.user.services.matrix-security-notify = lib.mkIf cfg.notify.enable {
      description = "Desktop popups for security alerts, on every machine";
      after = [ "graphical-session.target" ];
      wantedBy = [ "graphical-session.target" ];
      serviceConfig = {
        ExecStart = "/run/current-system/sw/bin/matrix log password boot access --watch --notify --alerts";
        Restart = "always";
        RestartSec = 30;
      };
    };

    # Built here, reached through `matrix security` rather than from PATH —
    # see matrix/system/matrix for why there is one entry point.
    services.security-manager.package = printer.mkApp {
        name = "security-manager";
        displayName = "matrix security";
        description = "Security tooling: the network-device inventory, and how exposed each machine is.";
        usage = "matrix security <command> [--json]";

        help = [
          {
            section = "Commands";
            items = [
              { action = "(nothing)"; desc = "The same as compare"; }
              { action = "compare"; desc = "Every machine side by side: firewall, ports, SSH, logins, VPN, tailnet, watchers"; }
              { action = "compare --json"; desc = "The same, one object per machine with how it was reached"; }
              { action = "network"; desc = "Every device seen on the local network, their names, and the Wi-Fi networks you trust"; }
              { action = "shield"; desc = "This host: firewall, open ports, SSH logins, sessions, sudo, VPN, Tor, the machine itself"; }
            ];
          }
          {
            section = "Older forms";
            items = [
              { action = "list network-device"; desc = "The same as network list"; }
              { action = "config network-device rename <mac> <name>"; desc = "The same as network rename <mac> <name>"; }
            ];
          }
          {
            section = "Logs";
            items = [
              { action = "matrix log boot"; desc = "security-manager's events are read with matrix — also build, network-device, password, access"; }
              { action = "matrix log --help"; desc = "Every log kind matrix can show"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "--json"; desc = "Machine-readable output, and help"; }
              { action = "-h, --help"; desc = "Show this help; after any command, that command's"; }
            ];
          }
        ];

        topics = [ networkTopic shieldTopic ];

        paths = [
          { name = "inventory"; path = cfg.stateDir; desc = "One <host>-network_devices.json per machine; shared by Syncthing"; }
          { name = "this host"; path = cfg.statePath; desc = "Running per-MAC totals and addresses, written by the network-device watcher"; }
          { name = "names"; path = cfg.namesPath; desc = "MAC → friendly name; one file per host, merged on read"; }
          { name = "trusted wi-fi"; path = "${cfg.stateDir}/${currentHost}${wifiSuffix}"; desc = "The Wi-Fi networks you trust; one file per host, merged on read"; }
          { name = "declared"; path = "${shieldJson}"; desc = "This host's firewall, SSH and services, as built — what the shield compares against"; }
        ];

        # iproute2 for ss and ip (the shield's ports). docker and tailscale are
        # not inputs: they come from the host when it has them, and the shield
        # says so when it does not.
        runtimeInputs = with pkgs; [ openssh jq coreutils util-linux systemd iproute2 ];

        # The _OVERRIDE forms let the smoke tests point at a scratch directory
        # without a rebuild — same convention fct and the logger use.
        preamble = ''
          HOSTS_JSON="${hostsJson}"
          DEVICES_JSON="${devicesJson}"
          CURRENT_HOST="${config.networking.hostName}"
          SMITH_STATE_DIR="''${SMITH_STATE_DIR_OVERRIDE:-${cfg.stateDir}}"
          SMITH_STATE_PATH="''${SMITH_STATE_PATH_OVERRIDE:-${cfg.statePath}}"
          SMITH_NAMES_PATH="''${SMITH_NAMES_PATH_OVERRIDE:-${cfg.namesPath}}"
          # The part of the filename after the host name. `list` merges every
          # host's file out of the shared state directory, so it needs to know
          # what those files are called — and deriving that from the very
          # options that name them is the only way the reader and the writer
          # cannot drift apart. They already had: the paths became
          # <host>-network_devices.json while the reader still globbed
          # devices-*.json, so `list network-device` found nothing on a host
          # whose inventory was 90KB and growing.
          SMITH_STATE_SUFFIX="${lib.removePrefix currentHost (baseNameOf cfg.statePath)}"
          SMITH_NAMES_SUFFIX="${lib.removePrefix currentHost (baseNameOf cfg.namesPath)}"
          SMITH_WIFI_SUFFIX="${wifiSuffix}"
          SMITH_WIFI_PATH="$SMITH_STATE_DIR/$CURRENT_HOST$SMITH_WIFI_SUFFIX"
          SHIELD_JSON="${shieldJson}"
          VPN_CLI="${vpnCli}"
          TOR_CLI="${torCli}"
          TAILSCALE_BIN="${tailscaleBin}"
          LOGIN_LOG_FILE="${loginLogFile}"
          # What the security update (matrix/system/matrix) found and could not fix.
          SECURITY_OPEN_FILE="''${SECURITY_OPEN_FILE_OVERRIDE:-''${HOME:-}/.local/state/matrix/security-open.json}"
        '';

        text = import ./security-manager-script.nix { };
    };
  };
}
