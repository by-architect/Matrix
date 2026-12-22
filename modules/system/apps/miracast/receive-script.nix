# receive-script — miracast-receive: this machine as a Miracast screen, run as
# root (`miracast receive` starts it with sudo). Returns the script text;
# ./default.nix puts the module's values in front of it:
#   INTERFACE      the Wi-Fi card to use ("" = the first one NetworkManager has)
#   DEFAULT_USER   whose desktop shows the picture when sudo does not say
#   PLAYER         the player miracle-sinkctl starts (it runs miracle-gst as that user)
#   WIFID_ARGS     more options for miracle-wifid (array)
#   SINKCTL_ARGS   options for miracle-sinkctl: audio, port, … (array)
#
# How it works:
#   1. Takes the Wi-Fi card from NetworkManager: MiracleCast runs its own
#      wpa_supplicant on it, so Wi-Fi is off until this ends.
#   2. Starts miracle-wifid on that card (its log: journalctl -t miracast-wifid)
#      and waits for its wpa_supplicant to answer.
#   3. Runs miracle-sinkctl's `run <card>` in this terminal: the machine is
#      visible to phones under its hostname until `quit` or Ctrl+D.
#   4. However it ends (quit, Ctrl+C, the terminal closed), stops wifid and
#      gives the card back to NetworkManager, which joins Wi-Fi again.
{ }:

''
  log() { printf 'miracast: %s\n' "$*"; }
  fail() { printf 'miracast: %s\n' "$*" >&2; exit 1; }

  case "''${1:-}" in
    -h | --help)
      echo "miracast-receive — show another device's screen here over Miracast."
      echo "Run as root: \`miracast receive\` starts it with sudo. It takes no options;"
      echo "its settings are programs.miracast.receive.* in the host file."
      exit 0
      ;;
  esac

  [ "$(id -u)" -eq 0 ] || fail "receiving needs root: run \`miracast receive\`, which starts this with sudo"

  # The card: the one the host names, else the first Wi-Fi card NetworkManager lists.
  card="$INTERFACE"
  if [ -z "$card" ]; then
    card="$(nmcli -t -f DEVICE,TYPE device status 2>/dev/null | awk -F: '$2 == "wifi" { print $1; exit }')" || true
  fi
  [ -n "$card" ] || fail "no Wi-Fi card found (NetworkManager lists none); name one in programs.miracast.receive.interface"
  [ -e "/sys/class/net/$card" ] || fail "$card is not a network card on this machine"
  ifindex="$(cat "/sys/class/net/$card/ifindex")"

  if pgrep -x miracle-wifid >/dev/null; then
    fail "already receiving (miracle-wifid runs): end that one first"
  fi

  # Whose desktop shows the picture: the user who ran sudo. The player runs as
  # them, on their Wayland session, with their sound.
  viewer="''${SUDO_USER:-$DEFAULT_USER}"
  uid="$(id -u "$viewer")" || fail "no user $viewer"
  runtime="/run/user/$uid"
  wayland=""
  for sock in "$runtime"/wayland-*; do
    if [ -S "$sock" ]; then
      wayland="''${sock##*/}"
      break
    fi
  done
  [ -n "$wayland" ] || fail "$viewer has no desktop session (no Wayland socket in $runtime): log in to the desktop first"
  export MIRACAST_VIEWER="$viewer" MIRACAST_RUNTIME="$runtime" MIRACAST_WAYLAND="$wayland"

  wifid_pid=""
  restore() {
    local status=$?
    trap - EXIT INT TERM HUP
    if [ -n "$wifid_pid" ] && kill -0 "$wifid_pid" 2>/dev/null; then
      kill "$wifid_pid" 2>/dev/null || true
      wait "$wifid_pid" 2>/dev/null || true
    fi
    # wifid stops its wpa_supplicant as it ends; one left behind would keep the card.
    pkill -f -- "-C /run/miracle/wifi" 2>/dev/null || true
    nmcli device set "$card" managed yes >/dev/null 2>&1 || true
    log "Wi-Fi is back on $card"
    exit "$status"
  }
  trap restore EXIT
  trap 'exit 130' INT TERM HUP

  log "taking $card from NetworkManager: Wi-Fi is off until this ends"
  nmcli device set "$card" managed no
  sleep 1

  # The udev rule tags Wi-Fi cards "miracle" (MiracleCast manages only those);
  # a card that was already there when the rule came gets it now.
  udevadm trigger --action=change --subsystem-match=net --sysname-match="$card" || true
  udevadm settle --timeout=10 || true

  rm -f "/run/miracle/wifi/$card"
  systemd-cat -t miracast-wifid miracle-wifid --interface "$card" "''${WIFID_ARGS[@]}" &
  wifid_pid=$!

  # wifid's wpa_supplicant makes its control socket once it is up.
  ready=0
  for _ in $(seq 1 40); do
    if [ -S "/run/miracle/wifi/$card" ]; then
      ready=1
      break
    fi
    kill -0 "$wifid_pid" 2>/dev/null || fail "miracle-wifid stopped: journalctl -t miracast-wifid says why"
    sleep 0.5
  done
  [ "$ready" -eq 1 ] || fail "$card did not start Wi-Fi Direct in 20 seconds: journalctl -t miracast-wifid says why (some cards need programs.miracast.receive.wifidArgs = [ \"--use-dev\" ])"
  sleep 1

  name="$(cat /proc/sys/kernel/hostname)"   # wifid's name for this machine: its hostname
  log "receiving as $name: on the phone, open Cast / Smart View / Screen mirroring and pick $name"
  log "type quit (or press Ctrl+D) to stop; Wi-Fi comes back then"
  miracle-sinkctl --external-player "$PLAYER" "''${SINKCTL_ARGS[@]}" run "$ifindex"
''
