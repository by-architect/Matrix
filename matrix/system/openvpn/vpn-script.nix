# vpn-script — the shell code of `matrix security shield vpn` (built in default.nix): OpenVPN connections from
# .ovpn files, one at a time. Needs no sudo: units are started through polkit, and the configs are kept in a folder
# the group matrix-vpn may write to.
{ ... }:

''
  log() {
    log_output --journal --tag matrix-openvpn --service openvpn --command "$1" --status "$2" --log "$3"
  }

  # A config's name, from its file name: letters, digits, - and _ only (it becomes a unit's name).
  name_of() {
    local base
    base="$(basename "$1")"
    base="''${base%.ovpn}"
    base="''${base%.conf}"
    printf '%s' "$base" | tr -c 'A-Za-z0-9_-' '-'
  }

  kept() { find "$STATE_DIR" -maxdepth 1 -name '*.ovpn' -printf '%f\n' 2>/dev/null | sed 's/\.ovpn$//' | sort; }

  # The connection that is up or starting, by its name; empty when none.
  running() {
    systemctl list-units --plain --no-legend --state=active,activating 'matrix-openvpn@*.service' 2>/dev/null \
      | awk 'NR == 1 {print $1}' | sed -n 's/^matrix-openvpn@\(.*\)\.service$/\1/p' || true
  }

  unit_do() {
    local out
    if ! out="$(systemctl "$1" "matrix-openvpn@$2.service" 2>&1)"; then
      fail "could not $1 the connection $2: $(printf '%s' "$out" | tail -n 1)"
      note "is $(id -un) in the group matrix-vpn? (programs.matrix-vpn.users, then log in again)"
      return 1
    fi
  }

  tor_order() { jq -r '.order // ""' "$TOR_STATE" 2>/dev/null || true; }

  # Copies a .ovpn file in, with the files it names beside it (ca, cert, key, tls-auth, tls-crypt, pkcs12…).
  keep_config() {
    local file="$1" name="$2" src_dir word arg
    src_dir="$(dirname "$(readlink -f "$file")")"
    install -m 0640 "$file" "$STATE_DIR/$name.ovpn"
    while read -r word arg _; do
      case "$word" in
        ca|cert|key|tls-auth|tls-crypt|tls-crypt-v2|pkcs12|dh|crl-verify|secret|auth-user-pass|askpass) ;;
        *) continue ;;
      esac
      [ -n "$arg" ] && [ "$arg" != "[inline]" ] || continue
      case "$arg" in /*) continue ;; esac
      if [ -f "$src_dir/$arg" ]; then
        mkdir -p "$STATE_DIR/$(dirname "$arg")"
        install -m 0640 "$src_dir/$arg" "$STATE_DIR/$arg"
      else
        warn "$name.ovpn names $arg, which is not next to it: the connection may fail"
      fi
    done < <(sed 's/\r$//' "$file" | grep -E '^[[:space:]]*[a-z-]+[[:space:]]+[^#;[:space:]]' || true)
  }

  # A user name and password, once, when the config asks for them without naming a file.
  ask_login() {
    local name="$1" user pass
    grep -qE '^[[:space:]]*auth-user-pass[[:space:]]*$' "$STATE_DIR/$name.ovpn" || return 0
    [ -s "$STATE_DIR/$name.auth" ] && return 0
    user="$(prompt_line "user name for $name")" || return 1
    prompt_has_tty || return 1
    printf '%s?%s password for %s: ' "$C_ACCENT" "$C_RESET" "$name" >&2
    IFS= read -rs pass < /dev/tty || return 1
    printf '\n' >&2
    ( umask 077; printf '%s\n%s\n' "$user" "$pass" > "$STATE_DIR/$name.auth" )
  }

  # Waits for the connection to come up, or to fail, and says which.
  wait_up() {
    local name="$1" since="$2" lines i
    for i in $(seq 90); do
      lines="$(journalctl -q --no-pager -o cat -t matrix-openvpn --since "@$since" 2>/dev/null || true)"
      if grep -q 'Initialization Sequence Completed' <<< "$lines"; then
        return 0
      fi
      if grep -qE 'AUTH_FAILED|Exiting due to fatal error|Options error' <<< "$lines" \
         || ! systemctl is-active --quiet "matrix-openvpn@$name.service"; then
        fail "the connection $name failed:"
        grep -E 'AUTH_FAILED|fatal|error|Error' <<< "$lines" | tail -n 5 >&2 || true
        return 1
      fi
      [ $((i % 10)) -eq 0 ] && note "still connecting ($i s)…"
      sleep 1
    done
    warn "the connection $name has not come up in 90 s; it keeps trying (matrix security shield vpn log)"
    return 1
  }

  cmd_up() {
    local arg="''${1:-}" name since current choice
    local -a names=()
    if [ -z "$arg" ]; then
      mapfile -t names < <(kept)
      [ "''${#names[@]}" -gt 0 ] || { fail "no kept configs: matrix security shield vpn up <file.ovpn>"; return 1; }
      choice="$(prompt_choice "Connect with" "''${names[@]}")" || return 1
      name="''${names[$((choice - 1))]}"
    elif [ -f "$arg" ]; then
      name="$(name_of "$arg")"
      keep_config "$arg" "$name"
      note "kept as $name ($STATE_DIR/$name.ovpn)"
    else
      name="$(name_of "$arg")"
      [ -f "$STATE_DIR/$name.ovpn" ] || { fail "no file $arg, and no kept config $name (matrix security shield vpn list)"; return 1; }
    fi
    ask_login "$name" || return 1

    if [ "$(tor_order)" = first ] && ! grep -qiE '^[[:space:]]*(proto[[:space:]]+tcp|remote[[:space:]]+.*tcp)' "$STATE_DIR/$name.ovpn"; then
      warn "Tor is on and first: $name may have only UDP servers, which Tor cannot carry (matrix security shield tor last)"
    fi

    current="$(running)"
    if [ -n "$current" ] && [ "$current" != "$name" ]; then
      unit_do stop "$current" || return 1
    fi
    since="$(date +%s)"
    if [ "$current" = "$name" ]; then unit_do restart "$name" || return 1; else unit_do start "$name" || return 1; fi
    if wait_up "$name" "$since"; then
      log up success "connected with $name"
      cmd_status
    else
      log up fail "could not connect with $name"
      return 1
    fi
  }

  cmd_down() {
    local name
    name="$(running)"
    [ -n "$name" ] || { note "no connection is up"; return 0; }
    unit_do stop "$name" || return 1
    log down success "disconnected from $name"
    cmd_status
  }

  # Everything status says, as one JSON object.
  status_json() {
    local name state="off" dev="" addr="" rx=0 tx=0 since=0 via="" order
    name="$(running)"
    order="$(tor_order)"
    if [ -n "$name" ]; then
      state=connecting
      dev="$(jq -r '.interface // ""' "$STATE_FILE" 2>/dev/null || true)"
      via="$(jq -r '.via // ""' "$STATE_FILE" 2>/dev/null || true)"
      since="$(jq -r '.since // 0' "$STATE_FILE" 2>/dev/null || echo 0)"
      if [ -n "$dev" ] && [ -e "/sys/class/net/$dev" ]; then
        addr="$(ip -4 -o addr show dev "$dev" 2>/dev/null | awk 'NR == 1 {print $4}')" || addr=""
        [ -n "$addr" ] && state=on
        rx="$(cat "/sys/class/net/$dev/statistics/rx_bytes" 2>/dev/null || echo 0)"
        tx="$(cat "/sys/class/net/$dev/statistics/tx_bytes" 2>/dev/null || echo 0)"
      fi
    fi
    jq -n -c --arg state "$state" --arg name "$name" --arg dev "$dev" --arg addr "$addr" --arg via "$via" \
      --arg order "$order" --argjson rx "''${rx:-0}" --argjson tx "''${tx:-0}" --argjson since "''${since:-0}" \
      --argjson kept "$(kept | jq -R . | jq -s -c .)" '
      { kind: "openvpn", state: $state, mode: (if $state == "off" then "off" else "on" end),
        name: $name, interface: $dev, address: $addr, since: $since, rxBytes: $rx, txBytes: $tx,
        tor: (if $order == "" then null else { order: $order } end),
        chain: (if $state == "off" then null
                elif $order == "first" then "this machine → Tor → VPN → internet"
                elif $order == "last" then "this machine → VPN → Tor → internet"
                else "this machine → VPN → internet" end),
        kept: $kept }'
  }

  cmd_status() {
    local s
    s="$(status_json)"
    if [ "''${1:-}" = --json ]; then jq . <<< "$s"; return 0; fi
    f() { jq -r "$1" <<< "$s"; }
    table_begin "vpn"
    table_columns "" what detail
    table_empty "nothing to report"
    case "$(f .state)" in
      on) table_row "$(cell success "●")" "connection" "$(f .name), $(f .interface) $(f .address)" ;;
      connecting) table_row "$(cell warning "◐")" "connection" "$(cell warning "$(f .name): connecting")" ;;
      *) table_row "$(cell muted "○")" "connection" "$(cell muted "none up")" ;;
    esac
    if [ "$(f .state)" != off ]; then
      table_row "$(cell dim "·")" "way out" "$(f .chain)"
      table_row "$(cell dim "·")" "since" "$(relative_time "@$(f .since)")"
      table_row "$(cell dim "·")" "transferred" "$(human_bytes "$(f .rxBytes)") in, $(human_bytes "$(f .txBytes)") out"
    fi
    table_row "$(cell dim "·")" "kept configs" "$(f '.kept | if length == 0 then "none" else join(", ") end')"
    table_end
  }

  cmd_list() {
    local name up
    up="$(running)"
    table_begin "kept vpn configs"
    table_columns "" name password file
    table_empty "none: matrix security shield vpn up <file.ovpn>"
    while read -r name; do
      [ -n "$name" ] || continue
      table_row "$(if [ "$name" = "$up" ]; then cell success "●"; else cell muted "○"; fi)" "$name" \
        "$(if [ -s "$STATE_DIR/$name.auth" ]; then printf 'kept'; elif grep -qE '^[[:space:]]*auth-user-pass' "$STATE_DIR/$name.ovpn"; then printf 'asked at up'; else printf -- '-'; fi)" \
        "$STATE_DIR/$name.ovpn"
    done < <(kept)
    table_end
  }

  cmd_forget() {
    local name
    name="$(name_of "''${1:?forget needs a name}")"
    [ -f "$STATE_DIR/$name.ovpn" ] || { fail "no kept config $name"; return 1; }
    [ "$(running)" = "$name" ] && { unit_do stop "$name" || return 1; }
    rm -f "$STATE_DIR/$name.ovpn" "$STATE_DIR/$name.auth"
    note "forgot $name"
  }

  cmd_check() {
    local ip
    ip="$(curl -s --max-time 20 https://api.ipify.org 2>/dev/null || true)"
    if [ -n "$ip" ]; then printf 'the internet sees %s\n' "$(cell bold "$ip")"; else fail "no answer from api.ipify.org"; return 1; fi
  }

  cmd_log() { journalctl -q --no-pager -o short -t matrix-openvpn -n "''${1:-40}"; }

  if help_wanted "$@"; then help_output "$@"; exit 0; fi

  case "''${1:-}" in
    "") help_output ;;
    status) shift; cmd_status "$@" ;;
    up) shift; cmd_up "$@" ;;
    down | off) cmd_down ;;
    list) cmd_list ;;
    forget) shift; cmd_forget "$@" ;;
    check) cmd_check ;;
    log) shift; cmd_log "$@" ;;
    help) shift; help_output "$@" ;;
    --json) help_output --json ;;
    *) fail "unknown command: $1"; echo >&2; help_output >&2; exit 1 ;;
  esac
''
