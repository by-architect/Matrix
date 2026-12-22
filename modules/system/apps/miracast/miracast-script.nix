# miracast-script — the `miracast` command (also `matrix miracast`). Returns
# the script text; ./default.nix puts the module's values in front of it:
#   INTERFACE   the Wi-Fi card ("" = the first one NetworkManager has)
#   SEND_BIN    GNOME Network Displays, which casts this screen
#   RECEIVER    miracast-receive, the root half of `receive` (./receive-script.nix)
#   SUDO        sudo's setuid wrapper
#   TERMINAL    the terminal `receive` opens when it has none (array: program and its -e)
#   SELF        this command's own path, for that terminal
{ }:

''
  fail() { printf 'miracast: %s\n' "$*" >&2; exit 1; }

  usage() {
    cat <<'EOF'
  miracast — Miracast on this machine: its screen on a TV, or a phone's screen here.

  Usage: miracast <command>        (the same as: matrix miracast <command>)

  Commands:
    send        Cast this screen to a TV or Miracast dongle: opens GNOME Network Displays, pick the TV there
    receive     Show a phone's or another computer's screen here, until you type quit
    status      The Wi-Fi card, whether it can do Miracast, and what runs now
    -h, --help  Show this help

  Notes:
    receive     Wi-Fi is off while it runs (the card is the Miracast link); it comes back when receive ends
    name        Phones see this machine under its hostname
    no terminal receive opens one itself when it has none (the app launcher's entry)
    logs        journalctl -t miracast-send, journalctl -t miracast-wifid
  EOF
  }

  # The card: the one the host names, else the first Wi-Fi card NetworkManager lists.
  wifi_card() {
    if [ -n "$INTERFACE" ]; then
      echo "$INTERFACE"
      return
    fi
    nmcli -t -f DEVICE,TYPE device status 2>/dev/null | awk -F: '$2 == "wifi" { print $1; exit }' || true
  }

  cmd_send() {
    if [ -z "''${WAYLAND_DISPLAY:-}" ] && [ -z "''${DISPLAY:-}" ]; then
      fail "send opens a window: run it on the desktop (a terminal there, or the app launcher's \"Cast screen\")"
    fi
    if pgrep -f gnome-network-displays >/dev/null; then
      echo "miracast: GNOME Network Displays is already open"
      return 0
    fi
    setsid -f systemd-cat -t miracast-send "$SEND_BIN" >/dev/null 2>&1
    echo "miracast: GNOME Network Displays is open: pick the TV in its list (its log: journalctl -t miracast-send)"
  }

  cmd_receive() {
    # From the app launcher there is no terminal for miracle-sinkctl (and
    # sudo) to talk to: open one, running this again.
    if [ ! -t 0 ] || [ ! -t 1 ]; then
      if [ -z "''${WAYLAND_DISPLAY:-}" ] && [ -z "''${DISPLAY:-}" ]; then
        fail "receive needs a terminal: run it in one"
      fi
      setsid -f "''${TERMINAL[@]}" "$SELF" receive >/dev/null 2>&1
      return 0
    fi
    if [ "$(id -u)" -eq 0 ]; then
      exec "$RECEIVER"
    fi
    exec "$SUDO" "$RECEIVER"
  }

  row() { printf '  %-14s %s\n' "$1" "$2"; }

  cmd_status() {
    local card phy modes p2p state receiving sending
    card="$(wifi_card)"
    echo "Miracast"
    if [ -z "$card" ]; then
      row "Wi-Fi card" "none found (NetworkManager lists none)"
    else
      row "Wi-Fi card" "$card"
      phy="$(iw dev "$card" info 2>/dev/null | awk '/wiphy/ { print "phy" $2; exit }')" || true
      modes="$(iw phy "$phy" info 2>/dev/null)" || true
      if [ -z "$phy" ]; then
        p2p="unknown (iw does not know $card)"
      elif grep -q 'P2P-GO' <<<"$modes" && grep -q 'P2P-client' <<<"$modes"; then
        p2p="yes"
      else
        p2p="no: this card cannot do Wi-Fi Direct, which Miracast needs"
      fi
      row "Wi-Fi Direct" "$p2p"
      state="$(nmcli -t -f DEVICE,STATE device status 2>/dev/null | awk -F: -v d="$card" '$1 == d { print $2; exit }')" || true
      row "Wi-Fi" "''${state:-unknown}"
    fi
    receiving="no"
    if pgrep -x miracle-wifid >/dev/null; then receiving="yes: Wi-Fi is off until it ends"; fi
    row "receiving" "$receiving"
    sending="no"
    if pgrep -f gnome-network-displays >/dev/null; then sending="GNOME Network Displays is open"; fi
    row "sending" "$sending"
  }

  for arg in "$@"; do
    case "$arg" in
      -h | --help)
        usage
        exit 0
        ;;
    esac
  done

  case "''${1:-}" in
    send) cmd_send ;;
    receive) cmd_receive ;;
    status) cmd_status ;;
    help) usage ;;
    "")
      usage
      exit 1
      ;;
    *)
      echo "miracast: unknown command: $1" >&2
      echo >&2
      usage >&2
      exit 1
      ;;
  esac
''
