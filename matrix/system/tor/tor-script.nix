# tor-script — the shell code of `matrix security shield tor` (built in default.nix): the switch that sends this
# machine's traffic through Tor, and the order it goes in with the VPN. Needs no sudo: the units are started through
# polkit, the switch and the order are files in a folder the group matrix-vpn may write to, and Tor's control socket
# is the group tor's.
{ ... }:

''
  log() { log_output --journal --tag matrix-tor --service tor --command "$1" --status "$2" --log "$3"; }

  order() {
    local o=""
    o="$(cat "$STATE_DIR/order" 2>/dev/null || true)"
    case "$o" in first | last) printf '%s' "$o" ;; *) printf '%s' "$DEFAULT_ORDER" ;; esac
  }

  unit_do() {
    local out
    if ! out="$(systemctl "$1" "$2" 2>&1)"; then
      fail "could not $1 $2: $(printf '%s' "$out" | tail -n 1)"
      note "is $(id -un) in the group matrix-vpn? (programs.matrix-tor.users, then log in again)"
      return 1
    fi
  }

  # Tor's control socket: one question, its answer lines.
  control() {
    [ -w "$CONTROL" ] || return 1
    printf 'AUTHENTICATE\r\n%s\r\nQUIT\r\n' "$1" | timeout 5 socat - "UNIX-CONNECT:$CONTROL" 2>/dev/null | tr -d '\r'
  }

  # How far Tor has started, 0–100; empty when it cannot be asked.
  bootstrap() {
    control "GETINFO status/bootstrap-phase" | sed -n 's/.*PROGRESS=\([0-9]*\).*/\1/p' | head -n 1
  }

  # The VPN that is up, by its name (matrix/system/openvpn), to reconnect it the new way.
  vpn_up() {
    systemctl list-units --plain --no-legend --state=active,activating 'matrix-openvpn@*.service' 2>/dev/null \
      | awk 'NR == 1 {print $1}' || true
  }
  vpn_follow() {
    local unit
    unit="$(vpn_up)"
    [ -n "$unit" ] || return 0
    note "reconnecting the VPN the new way (''${unit#matrix-openvpn@})"
    systemctl restart "$unit" 2>/dev/null || warn "could not restart $unit: matrix security shield vpn up"
  }

  status_json() {
    local state=off unit tor progress="" since=0 o
    o="$(order)"
    unit="$(systemctl is-active "$ROUTE_UNIT" 2>/dev/null || true)"
    tor="$(systemctl is-active tor.service 2>/dev/null || true)"
    if [ -e "$RUN_STATE" ]; then
      state=on
      since="$(jq -r '.since // 0' "$RUN_STATE" 2>/dev/null || echo 0)"
      o="$(jq -r '.order // empty' "$RUN_STATE" 2>/dev/null || printf '%s' "$o")"
      progress="$(bootstrap || true)"
      [ "''${progress:-0}" -lt 100 ] && state=starting
      [ "$tor" = active ] || state=broken
    elif [ -e "$FLAG" ]; then
      state=switched-on
    fi
    jq -n -c --arg state "$state" --arg order "$o" --arg tor "''${tor:-unknown}" --arg route "''${unit:-unknown}" \
      --arg progress "$progress" --argjson since "''${since:-0}" --arg vpn "$(vpn_up)" '
      { state: $state, mode: (if $state == "off" then "off" else "on" end), order: $order,
        tor: $tor, routes: $route, bootstrap: ($progress | tonumber? // null), since: $since,
        vpn: (if $vpn == "" then null else ($vpn | sub("^matrix-openvpn@"; "") | sub("\\.service$"; "")) end),
        chain: (if $state == "off" then null
                elif $vpn == "" then "this machine → Tor → internet"
                elif $order == "first" then "this machine → Tor → VPN → internet"
                else "this machine → VPN → Tor → internet" end) }'
  }

  cmd_status() {
    local s
    s="$(status_json)"
    if [ "''${1:-}" = --json ]; then jq . <<< "$s"; return 0; fi
    f() { jq -r "$1" <<< "$s"; }
    table_begin "tor"
    table_columns "" what detail
    table_empty "nothing to report"
    case "$(f .state)" in
      on) table_row "$(cell success "●")" "tor" "on: $(f .chain)" ;;
      starting) table_row "$(cell warning "◐")" "tor" "$(cell warning "starting ($(f '.bootstrap // 0')%): nothing gets out until it is done")" ;;
      broken) table_row "$(cell error "○")" "tor" "$(cell error "Tor is $(f .tor): nothing gets out (matrix security shield tor log)")" ;;
      switched-on) table_row "$(cell warning "◐")" "tor" "$(cell warning "switched on, but its rules are not in ($ROUTE_UNIT is $(f .routes))")" ;;
      *) table_row "$(cell muted "○")" "tor" "$(cell muted "off: the direct way")" ;;
    esac
    table_row "$(cell dim "·")" "order with the VPN" "$(f .order): $(if [ "$(f .order)" = first ]; then printf 'this machine → Tor → VPN → internet'; else printf 'this machine → VPN → Tor → internet'; fi)"
    table_row "$(cell dim "·")" "vpn" "$(f '.vpn // "none up"')"
    [ "$(f .state)" = off ] || table_row "$(cell dim "·")" "since" "$(relative_time "@$(f .since)")"
    table_row "$(cell dim "·")" "not through Tor" "the tailnet, this machine, its local networks"
    table_end
  }

  cmd_on() {
    local i p=""
    if ! : > "$FLAG" 2>/dev/null; then
      fail "cannot write $FLAG: is $(id -un) in the group matrix-vpn?"
      return 1
    fi
    unit_do start tor.service || return 1
    if ! unit_do start "$ROUTE_UNIT"; then
      # Off again, so the next start does not try the same.
      rm -f "$FLAG" 2>/dev/null || true
      unit_do stop tor.service || true
      note "Tor's rules could not be put in, so Tor is off again: matrix security shield tor log"
      return 1
    fi
    log on success "switched on ($(order))"
    for i in $(seq 90); do
      p="$(bootstrap || true)"
      [ "''${p:-0}" -ge 100 ] && break
      [ $((i % 10)) -eq 0 ] && note "Tor is starting: ''${p:-0}%"
      sleep 1
    done
    [ "''${p:-0}" -ge 100 ] || warn "Tor has not finished starting in 90 s (''${p:-?}%): nothing gets out until it has"
    vpn_follow
    cmd_status
  }

  cmd_off() {
    unit_do stop "$ROUTE_UNIT" || return 1
    unit_do stop tor.service || true
    rm -f "$FLAG" 2>/dev/null || warn "$FLAG could not be removed: Tor comes back at the next start"
    log off success "switched off"
    vpn_follow
    cmd_status
  }

  cmd_order() {
    if ! printf '%s\n' "$1" > "$STATE_DIR/order" 2>/dev/null; then
      fail "cannot write $STATE_DIR/order: is $(id -un) in the group matrix-vpn?"
      return 1
    fi
    log order success "order: $1"
    if [ -e "$RUN_STATE" ]; then
      unit_do restart "$ROUTE_UNIT" || return 1
      vpn_follow
    fi
    cmd_status
  }

  cmd_check() {
    local out
    out="$(curl -s --max-time 30 https://check.torproject.org/api/ip 2>/dev/null || true)"
    if ! jq -e . <<< "$out" >/dev/null 2>&1; then
      fail "no answer from check.torproject.org"
      return 1
    fi
    if [ "$(jq -r .IsTor <<< "$out")" = true ]; then
      printf '%s through Tor, seen as %s\n' "$(cell success "yes:")" "$(jq -r .IP <<< "$out")"
    else
      printf '%s not through Tor, seen as %s\n' "$(cell error "no:")" "$(jq -r .IP <<< "$out")"
      return 1
    fi
  }

  cmd_new() {
    if control "SIGNAL NEWNYM" | grep -q '^250 OK'; then
      note "new circuits for new connections"
    else
      fail "Tor did not answer on $CONTROL (is it on, and $(id -un) in the group tor?)"
      return 1
    fi
  }

  cmd_log() { journalctl -q --no-pager -o short -u tor.service -t matrix-tor -n "''${1:-40}"; }

  if help_wanted "$@"; then help_output "$@"; exit 0; fi

  case "''${1:-}" in
    "") help_output ;;
    status) shift; cmd_status "$@" ;;
    on) cmd_on ;;
    off) cmd_off ;;
    toggle) if [ -e "$FLAG" ] || [ -e "$RUN_STATE" ]; then cmd_off; else cmd_on; fi ;;
    first | last) cmd_order "$1" ;;
    check) cmd_check ;;
    new) cmd_new ;;
    log) shift; cmd_log "$@" ;;
    help) shift; help_output "$@" ;;
    --json) help_output --json ;;
    *) fail "unknown command: $1"; echo >&2; help_output >&2; exit 1 ;;
  esac
''
