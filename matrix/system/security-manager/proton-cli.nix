# The existing OpenVPN picker still handles named connections and .ovpn imports.
{ printer, pkgs, lib, openvpn, help }:
printer.mkApp (help // {
  name = "matrix-proton";
  displayName = "matrix security shield vpn";
  runtimeInputs = [ pkgs.systemd ];
  preamble = ''
    OPENVPN=${lib.escapeShellArg openvpn}
    STATE=/run/matrix/proton.json
  '';
  text = ''
    if help_wanted "$@"; then help_output "$@"; exit 0; fi

    auto_status() {
      jq -r '"Auto-connect  " + (if .autoconnect == true then "on" elif .autoconnect == false then "off" else "unknown" end)' <<< "$1"
    }

    status() {
      local state
      state="$(cat "$STATE" 2>/dev/null || echo '{"proton":true,"state":"unknown","ready":false}')"
      if jq -e '.state == "on"' <<< "$state" >/dev/null &&
         { [ ! -d /sys/class/net/wg-proton ] || [ "$(( $(date +%s) - $(stat -c %Y "$STATE") ))" -gt 30 ]; }; then
        state="$(jq '.state = "unknown"' <<< "$state")"
      fi
      if [ -n "$OPENVPN" ] && jq -e '.state == "off"' <<< "$state" >/dev/null; then
        local other
        other="$("$OPENVPN" status --json)"
        if jq -e '.state != "off"' <<< "$other" >/dev/null; then
          if [ "''${1:-}" = --json ]; then
            jq --argjson policy "$state" '.proton = true | .autoconnect = $policy.autoconnect' <<< "$other"
          else
            "$OPENVPN" status
            auto_status "$state"
          fi
          return
        fi
      fi
      if [ "''${1:-}" = --json ]; then jq . <<< "$state"; return; fi
      jq -r '"Proton VPN  " + .state + "  " + (.mode // "")' <<< "$state"
      auto_status "$state"
      if ! jq -e '.ready' <<< "$state" >/dev/null; then
        warn "$(jq -r '.profileError // "No usable Proton WireGuard profile. Check the vault item and run matrix vault pull."' <<< "$state")"
        if jq -e '.autoconnect == true' <<< "$state" >/dev/null; then
          warn "Untrusted Wi-Fi stays blocked. To allow direct traffic, run matrix security shield vpn autoconnect off."
        fi
      fi
      if jq -e '.state == "connecting"' <<< "$state" >/dev/null &&
          jq -e '.order == "first"' /run/matrix/tor.json >/dev/null 2>&1; then
        warn "WireGuard needs UDP. Run matrix security shield tor last to send Tor over Proton."
      fi
      if jq -e '.state == "blocked"' <<< "$state" >/dev/null; then
        note "Direct Wi-Fi stays blocked until reconnect or a trusted network."
      fi
    }

    case "''${1:-}" in
      ""|status) status "''${2:-}" ;;
      autoconnect)
        case "''${2:-}" in
          on|off|default)
            systemctl start "matrix-proton-autoconnect-$2.service"
            status ;;
          ""|status) status ;;
          *) fail "Use autoconnect on, off or default."; exit 1 ;;
        esac ;;
      connect|proton)
        systemctl start matrix-proton-connect.service || {
          status
          fail "Could not start Proton VPN. Check matrix-proton-connect.service."
          exit 1
        }
        status ;;
      disconnect|down|off)
        if [ -n "$OPENVPN" ] && [ -s /run/matrix/vpn.json ]; then "$OPENVPN" down; fi
        systemctl start matrix-proton-disconnect.service
        status ;;
      *)
        if [ -n "$OPENVPN" ]; then exec "$OPENVPN" "$@"; fi
        fail "Use connect, disconnect, autoconnect or status."
        exit 1 ;;
    esac
  '';
})
