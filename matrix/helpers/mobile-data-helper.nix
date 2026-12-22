# The same network decision for Syncthing and for either side of an rsync pair.
# Run the probe on the machine using the connection. Only the configured hotspot
# asks its phone about Data Saver, using the existing SSH host and known key.
{ lib }:

let
  machines = import ./machines.nix { };
  allowed = machine:
    !((machine.consumableNetwork or false) && !(machine.sync.continueOnMobileData or true));

  # Nixup runs the guard as root. Its SSH user needs su for Android's netpolicy
  # service. The route is only for the size limit or an explicit mobile ban.
  androidCheck = { saver, hotspot, checkRoute }: ''
    PATH=/system/bin:$PATH
    ${lib.optionalString saver ''
      case "$(cmd netpolicy get restrict-background 2>/dev/null)" in
        *": enabled"|enabled) echo saver; exit 0 ;;
        *": disabled"|disabled) ;;
        *) echo unknown; exit 0 ;;
      esac
    ''}
    ${if hotspot then "echo mobile" else if !checkRoute then "echo free" else ''
      case "$(ip -4 route get 1.1.1.1 2>/dev/null || ip -6 route get 2606:4700:4700::1111 2>/dev/null)" in
        *" dev wlan"*|*" dev eth"*) echo free ;;
        *) echo mobile ;;
      esac
    ''}
  '';

  # Only an active Wi-Fi SSID counts. Do not confuse a saved profile or a
  # nearby phone with this computer's connection. Keep the old metered rule
  # for other networks, ignoring virtual interfaces.
  computerCheck = hotspot: ''
    export LC_ALL=C
    ${lib.optionalString (hotspot != null) ''
      if nmcli -t -f ACTIVE,SSID device wifi list --rescan no 2>/dev/null |
        awk -v name=${lib.escapeShellArg hotspot} '/^yes:/ && tolower(substr($0,5)) == tolower(name) { found=1 } END { exit !found }'; then
        echo hotspot
        exit 0
      fi
    ''}
    nmcli -t -f GENERAL.TYPE,GENERAL.STATE,GENERAL.METERED device show 2>/dev/null | awk -F: '
      $1 == "GENERAL.TYPE" { type = $2 }
      $1 == "GENERAL.STATE" { state = $2 }
      $1 == "GENERAL.METERED" && state ~ /connected/ && state !~ /disconnected/ && type !~ /^(loopback|tun|wireguard|bridge|veth|dummy)$/ {
        connected = 1
        if ($2 ~ /^yes/) metered = 1
      }
      END { if (connected) print (metered ? "mobile" : "free") }'
  '';

  # A failed probe must not abort a runner under set -e. Both the outer SSH
  # and the command on the remote machine have a deadline.
  probe = sshPrefix: android: cmd:
    let
      shell = if android && sshPrefix != null then "su" else "sh";
      command = "timeout 8 ${shell} -c ${lib.escapeShellArg cmd}";
      run = if sshPrefix == null then command
            else "timeout 15 ${sshPrefix} ${lib.escapeShellArg command}";
    in ''
      # shellcheck disable=SC1003,SC2016
      NETWORK_RAW="$(${run} 2>/dev/null || true)"
    '';
in
rec {
  inherit allowed;

  policy = { machine, override ? null, sshPrefix ? null }:
    let
      android = machine.system == "android";
      hotspot = machine.sync.hotspotHost or null;
      phone = if hotspot == null then machine
        else if (machines.${hotspot}.system or null) == "android" then machines.${hotspot}
        else throw "matrix.machine.sync.hotspotHost must name an Android host, got ${hotspot}";
      saver = (android || hotspot != null) && (phone.sync.pauseOnDataSaver or false);
      ownLimit = machine.sync.maxMobileSyncBytes or null;
      phoneLimit = phone.sync.maxMobileSyncBytes or null;
      allow = m: if override != null then override else allowed m;
      active = (machine.consumableNetwork or false)
        && (saver || hotspot != null || !(allow machine) || ownLimit != null);
      mobileRule = m: limit:
        if !(allow m) then "blocked" else if limit == null then "free" else toString limit;
      check = if android then androidCheck {
        inherit saver;
        hotspot = false;
        checkRoute = !(allow machine) || ownLimit != null;
      } else computerCheck hotspot;
      phoneSsh = "ssh -n -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=yes ${lib.escapeShellArg hotspot}";
    in {
      inherit active saver;
      hasLimit = active && (ownLimit != null || phoneLimit != null);
      # NETWORK_POLICY is free, blocked, saver, unknown or a positive byte limit.
      script = lib.optionalString active ''
        ${probe sshPrefix android check}
        MOBILE_RULE=${mobileRule machine ownLimit}
        ${lib.optionalString (hotspot != null) ''
          if [ "$NETWORK_RAW" = hotspot ]; then
            MOBILE_RULE=${mobileRule phone phoneLimit}
            ${if saver then probe phoneSsh true (androidCheck {
              inherit saver;
              hotspot = true;
              checkRoute = false;
            }) else "NETWORK_RAW=mobile"}
          fi
        ''}
        case "$NETWORK_RAW" in
          saver|free) NETWORK_POLICY=$NETWORK_RAW ;;
          mobile) NETWORK_POLICY=$MOBILE_RULE ;;
          *) NETWORK_POLICY=unknown ;;
        esac
      '';
    };

  # Other Matrix sync timers have no file queue to measure. Hold their
  # scheduled runs for Data Saver without changing their other network rules.
  dataSaverCheck = hostName:
    let network = policy { machine = machines.${hostName}; };
    in lib.optionalString (network.active && network.saver) ''
      ${network.script}
      case "$NETWORK_POLICY" in
        saver) log warn "skipped: Data Saver is on"; exit 0 ;;
        unknown) log warn "skipped: could not check Data Saver"; exit 0 ;;
      esac
    '';
}
