# route-script — the shell code of `matrix-tor-route` (built in default.nix): the rules that send this machine's
# traffic through Tor, in chains of their own, safe to put in twice.
#
#   nat OUTPUT     MATRIX-TOR      DNS to Tor's DNS port; TCP to Tor's transparent port; what stays out of Tor
#                                  (the tailnet, this machine, the local networks, Tor itself, Tailscale's own
#                                  connections, and by the order the VPN's tunnel or its connection) returns
#   filter OUTPUT  MATRIX-TOR      the same exceptions let out, everything else refused (ip6tables too)
#   filter FORWARD MATRIX-TOR-FWD  containers and VMs: the tailnet and the local networks only (DOCKER-USER too)
#   filter INPUT   MATRIX-TOR-IN   the answers to what nat sent to Tor: a question to Tailscale's DNS server
#                                  (100.100.100.100) is answered by Tor in its name, on lo, which Tailscale's own
#                                  rule (ts-input) drops as a forged tailnet address; kept first (refresh)
#   ip rule        uidrange tor    Tor first: Tor's own connections leave by the Wi-Fi or cable (table TABLE),
#                                  never into a VPN that rides on Tor
{ ... }:

''
  CMD="''${1:-}"

  log() { log_output --journal --tag matrix-tor --service tor --command "$CMD" --status "$1" --log "$2"; }

  order() {
    local o=""
    o="$(cat "$STATE_DIR/order" 2>/dev/null || true)"
    case "$o" in first | last) printf '%s' "$o" ;; *) printf '%s' "$DEFAULT_ORDER" ;; esac
  }

  ipt() { iptables -w "$@"; }
  ip6t() { ip6tables -w "$@"; }

  # Tailscale marks every connection of its own (0x80000 in 0xff0000): its tunnels, DERP, its control server.
  TS_MARK="0x80000/0xff0000"
  # A DNS question for a tailnet name (…ts.net), as it is written in the packet.
  TS_NAME=(-m string --algo bm --icase --hex-string "|02|ts|03|net|00|")

  chains_down() {
    local t
    for t in nat filter; do
      while ipt -t "$t" -D OUTPUT -j MATRIX-TOR 2>/dev/null; do :; done
      ipt -t "$t" -F MATRIX-TOR 2>/dev/null || true
      ipt -t "$t" -X MATRIX-TOR 2>/dev/null || true
    done
    while ip6t -D OUTPUT -j MATRIX-TOR 2>/dev/null; do :; done
    ip6t -F MATRIX-TOR 2>/dev/null || true
    ip6t -X MATRIX-TOR 2>/dev/null || true
    for chain in FORWARD DOCKER-USER; do
      while ipt -D "$chain" -j MATRIX-TOR-FWD 2>/dev/null; do :; done
      while ip6t -D "$chain" -j MATRIX-TOR-FWD 2>/dev/null; do :; done
    done
    ipt -F MATRIX-TOR-FWD 2>/dev/null || true
    ipt -X MATRIX-TOR-FWD 2>/dev/null || true
    ip6t -F MATRIX-TOR-FWD 2>/dev/null || true
    ip6t -X MATRIX-TOR-FWD 2>/dev/null || true
    while ipt -D INPUT -j MATRIX-TOR-IN 2>/dev/null; do :; done
    ipt -F MATRIX-TOR-IN 2>/dev/null || true
    ipt -X MATRIX-TOR-IN 2>/dev/null || true
    while ip -4 rule del priority "$PRIORITY" 2>/dev/null; do :; done
    ip -4 route flush table "$TABLE" 2>/dev/null || true
  }

  # Tor first: the way out by the Wi-Fi or cable (the main table's default route that is not a tunnel), for Tor's
  # own connections. Empty when there is none, and then the rule finds nothing and they follow the main table.
  refresh_table() {
    local route
    ip -4 route flush table "$TABLE" 2>/dev/null || true
    # The default route with the lowest metric that is not a tunnel; one awk, so no pipe is cut short.
    route="$(ip -4 route show table main default 2>/dev/null | awk '
      $0 ~ / dev (tun|tap|wg|ppp|tailscale)/ { next }
      { m = 0; for (i = 1; i < NF; i++) if ($i == "metric") m = $(i + 1) + 0
        if (best == "" || m < bm) { best = $0; bm = m } }
      END { print best }')" || route=""
    if [ -n "$route" ]; then
      # shellcheck disable=SC2086
      ip -4 route replace $route table "$TABLE"
    fi
  }

  up() {
    local o net timesync=""
    o="$(order)"
    chains_down
    id systemd-timesync >/dev/null 2>&1 && timesync=yes

    # --- nat: where each connection goes ---------------------------------
    ipt -t nat -N MATRIX-TOR
    ipt -t nat -A MATRIX-TOR -m owner --uid-owner "$TOR_UID" -j RETURN
    ipt -t nat -A MATRIX-TOR -m mark --mark "$TS_MARK" -j RETURN
    [ "$o" = last ] && ipt -t nat -A MATRIX-TOR -m owner --gid-owner "$CARRIER_GROUP" -j RETURN
    ipt -t nat -A MATRIX-TOR -d 127.0.0.0/8 -j RETURN
    ipt -t nat -A MATRIX-TOR -p udp --dport 53 "''${TS_NAME[@]}" -j RETURN
    ipt -t nat -A MATRIX-TOR -p udp --dport 53 -j REDIRECT --to-ports "$DNS_PORT"
    ipt -t nat -A MATRIX-TOR -p tcp -d "$ONION_NET" -j REDIRECT --to-ports "$TRANS_PORT"
    ipt -t nat -A MATRIX-TOR -o tailscale0 -j RETURN
    for net in $LOCAL_NETS; do ipt -t nat -A MATRIX-TOR -d "$net" -j RETURN; done
    if [ "$o" = first ]; then
      ipt -t nat -A MATRIX-TOR -o tun+ -j RETURN
      ipt -t nat -A MATRIX-TOR -o tap+ -j RETURN
    fi
    ipt -t nat -A MATRIX-TOR -p tcp --syn -j REDIRECT --to-ports "$TRANS_PORT"
    ipt -t nat -I OUTPUT 1 -j MATRIX-TOR

    # --- filter: what may leave at all -----------------------------------
    ipt -N MATRIX-TOR
    ipt -A MATRIX-TOR -o lo -j ACCEPT
    # What nat sent to Tor's ports: the hook's outgoing card is the one chosen before the redirect (the Wi-Fi's),
    # never lo, so these are known by their new address.
    ipt -A MATRIX-TOR -d 127.0.0.0/8 -j ACCEPT
    ipt -A MATRIX-TOR -m owner --uid-owner "$TOR_UID" -j ACCEPT
    ipt -A MATRIX-TOR -m mark --mark "$TS_MARK" -j ACCEPT
    # Only the WireGuard carrier packets have this mark (security-manager/proton.py).
    [ "$o" = last ] && ipt -A MATRIX-TOR -p udp -m mark --mark 52176 -j ACCEPT
    # DNS over TCP would leave as itself: only Tor and Tailscale (above) ask that way.
    ipt -A MATRIX-TOR -p tcp --dport 53 -j REJECT --reject-with tcp-reset
    ipt -A MATRIX-TOR -o tailscale0 -j ACCEPT
    [ -n "$timesync" ] && ipt -A MATRIX-TOR -p udp --dport 123 -m owner --uid-owner systemd-timesync -j ACCEPT
    [ "$o" = last ] && ipt -A MATRIX-TOR -m owner --gid-owner "$CARRIER_GROUP" -j ACCEPT
    if [ "$o" = first ]; then
      ipt -A MATRIX-TOR -o tun+ -j ACCEPT
      ipt -A MATRIX-TOR -o tap+ -j ACCEPT
    fi
    for net in $LOCAL_NETS; do ipt -A MATRIX-TOR -d "$net" -j ACCEPT; done
    ipt -A MATRIX-TOR -p tcp -j REJECT --reject-with tcp-reset
    ipt -A MATRIX-TOR -j REJECT --reject-with icmp-port-unreachable
    ipt -I OUTPUT 1 -j MATRIX-TOR

    ip6t -N MATRIX-TOR
    ip6t -A MATRIX-TOR -o lo -j ACCEPT
    ip6t -A MATRIX-TOR -d ::1/128 -j ACCEPT
    ip6t -A MATRIX-TOR -m owner --uid-owner "$TOR_UID" -j ACCEPT
    ip6t -A MATRIX-TOR -m mark --mark "$TS_MARK" -j ACCEPT
    ip6t -A MATRIX-TOR -p tcp --dport 53 -j REJECT --reject-with tcp-reset
    # Tailscale's IPv6 DNS server answers tailnet names; any other question to it would be asked outside Tor.
    ip6t -A MATRIX-TOR -p udp --dport 53 "''${TS_NAME[@]}" -o tailscale0 -j ACCEPT
    ip6t -A MATRIX-TOR -p udp --dport 53 -j REJECT --reject-with icmp6-port-unreachable
    ip6t -A MATRIX-TOR -o tailscale0 -j ACCEPT
    [ -n "$timesync" ] && ip6t -A MATRIX-TOR -p udp --dport 123 -m owner --uid-owner systemd-timesync -j ACCEPT
    [ "$o" = last ] && ip6t -A MATRIX-TOR -m owner --gid-owner "$CARRIER_GROUP" -j ACCEPT
    if [ "$o" = first ]; then
      ip6t -A MATRIX-TOR -o tun+ -j ACCEPT
      ip6t -A MATRIX-TOR -o tap+ -j ACCEPT
    fi
    for net in $LOCAL_NETS6; do ip6t -A MATRIX-TOR -d "$net" -j ACCEPT; done
    ip6t -A MATRIX-TOR -p tcp -j REJECT --reject-with tcp-reset
    ip6t -A MATRIX-TOR -j REJECT --reject-with icmp6-adm-prohibited
    ip6t -I OUTPUT 1 -j MATRIX-TOR

    # --- forward: containers and VMs -------------------------------------
    ipt -N MATRIX-TOR-FWD
    ipt -A MATRIX-TOR-FWD -o tailscale0 -j RETURN
    for net in $LOCAL_NETS; do ipt -A MATRIX-TOR-FWD -d "$net" -j RETURN; done
    [ "$o" = first ] && ipt -A MATRIX-TOR-FWD -o tun+ -j RETURN
    ipt -A MATRIX-TOR-FWD -j REJECT --reject-with icmp-port-unreachable
    ip6t -N MATRIX-TOR-FWD
    ip6t -A MATRIX-TOR-FWD -o tailscale0 -j RETURN
    for net in $LOCAL_NETS6; do ip6t -A MATRIX-TOR-FWD -d "$net" -j RETURN; done
    ip6t -A MATRIX-TOR-FWD -j REJECT --reject-with icmp6-adm-prohibited
    for chain in FORWARD DOCKER-USER; do
      ipt -n -L "$chain" >/dev/null 2>&1 && ipt -I "$chain" 1 -j MATRIX-TOR-FWD
      ip6t -n -L "$chain" >/dev/null 2>&1 && ip6t -I "$chain" 1 -j MATRIX-TOR-FWD
    done

    # --- input: Tor's answers in another's name ---------------------------
    ipt -N MATRIX-TOR-IN
    ipt -A MATRIX-TOR-IN -i lo -m conntrack --ctstate DNAT -j ACCEPT
    ipt -I INPUT 1 -j MATRIX-TOR-IN

    # --- Tor's own way out -----------------------------------------------
    if [ "$o" = first ]; then
      refresh_table
      ip -4 rule add uidrange "$TOR_UID-$TOR_UID" lookup "$TABLE" priority "$PRIORITY"
    fi

    mkdir -p "$(dirname "$RUN_STATE")"
    printf '{"on":true,"order":"%s","since":%s}\n' "$o" "$(date +%s)" > "$RUN_STATE"
    chmod 0644 "$RUN_STATE"
    log success "everything through Tor ($o): this machine → $(if [ "$o" = first ]; then printf 'Tor → VPN'; else printf 'VPN → Tor'; fi) → internet"
  }

  down() {
    chains_down
    rm -f "$RUN_STATE"
    log success "Tor's rules taken out: the direct way again"
  }

  # Tailscale puts its own jump first in INPUT whenever it sets up its rules again, above ours.
  input_first() {
    if [ "$(ipt -S INPUT 2>/dev/null | sed -n 2p)" != "-A INPUT -j MATRIX-TOR-IN" ]; then
      while ipt -D INPUT -j MATRIX-TOR-IN 2>/dev/null; do :; done
      ipt -I INPUT 1 -j MATRIX-TOR-IN
    fi
  }

  refresh() {
    [ -e "$RUN_STATE" ] || exit 0
    input_first
    if [ "$(order)" = first ]; then refresh_table; fi
  }

  if help_wanted "$@"; then help_output "$@"; exit 0; fi

  case "$CMD" in
    # A start that fails part of the way takes out what it put in: a half set of rules would hold every
    # connection back with nothing to say why. Run as a child, so errexit applies inside it.
    up)
      if ! "$0" _up; then
        chains_down
        rm -f "$RUN_STATE"
        log fail "could not put Tor's rules in; took them out again (the direct way)"
        exit 1
      fi
      ;;
    _up) up ;;
    down) down ;;
    refresh) refresh ;;
    "") help_output ;;
    *) fail "unknown command: $CMD"; help_output >&2; exit 1 ;;
  esac
''
