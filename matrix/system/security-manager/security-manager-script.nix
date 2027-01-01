# security-manager-script — the shell behind `matrix security` (./default.nix).
#
# network: lists every device the network-device watcher has seen, merged
# from every host's file, gives devices friendly names, and keeps which Wi-Fi
# networks you trust. shield: how
# exposed this host is — firewall, listening ports, SSH logins, sessions,
# sudo — and the VPN command under `shield vpn`. compare (and the command on
# its own): the shield of every machine side by side, each asked over SSH.
# Returns the script text.
{ ... }:

''
  # security-manager does not show logs. Every log in this repo is read with
  # `matrix log`, including security-manager's own events — it was always the
  # same reader over the same journal with a different selector, and one tool
  # to remember beats two.
  #
  #   matrix log login          logins, every host
  #   matrix log network-device
  #
  # What stays here is what only security-manager can answer: the device
  # inventory and its names, and how exposed this host is right now.

  # Cells are joined on US (0x1f) rather than TAB when jq hands rows to bash:
  # TAB is whitespace to `read`, so an empty field would vanish and shift
  # every column after it.
  US=$'\x1f'

  # ====================================================================
  # network — the device inventory
  # ====================================================================

  # Friendly names, merged across every host.
  #
  # Each host renames into its own <host>-network_device_names.json, so two
  # machines never write the same file and Syncthing has nothing to conflict
  # over. A single shared names.json would have been last-write-wins plus a
  # trail of .sync-conflict files — the one thing per-host device files were
  # split up to avoid.
  #
  # Entries carry the time they were set, so merging is a real decision rather
  # than whichever file the glob reached last: for a MAC named on two hosts,
  # the most recent rename wins. A bare string is the pre-merge format and
  # sorts oldest, so names set before this still show up and lose to any
  # deliberate rename made since. An empty name is a removed one, and it wins
  # like any other rename — that is what makes removing a name stick.
  merged_names() {
    local f
    # Every file first, then one merge: comparing timestamps file by file
    # dropped them after the first file, so which name won depended on the
    # order the glob returned the files in.
    {
      for f in "$SMITH_STATE_DIR"/*"$SMITH_NAMES_SUFFIX" "$SMITH_STATE_DIR"/names.json; do
        [ -e "$f" ] || continue
        # An unreadable file is skipped rather than taking every name with it.
        jq -c 'select(type == "object")' "$f" 2>/dev/null || true
      done
    } | jq -c -s '
      map(to_entries) | add // []
      | map(if (.value | type) == "string"
            then { key: .key, value: { name: .value, at: "" } }
            else . end)
      | group_by(.key)
      | map({ key: .[0].key, value: (sort_by(.value.at // "") | last | .value.name // "") })
      | from_entries'
  }

  # Every device, merged across every host's inventory, as one JSON array,
  # most recently seen first.
  #
  # Reads every <host>-network_devices.json in the state directory rather
  # than asking each host over SSH. Each host writes only its own file, so
  # Syncthing can share the directory without two machines ever writing the
  # same one — and the table works offline, which an SSH fan-out never did.
  #
  # This is state, not a log: a running per-MAC total cannot be rebuilt from
  # a window of the journal.
  network_rows_json() {
    local names_path="$SMITH_NAMES_PATH" f host names
    ensure_json "$names_path"
    names="$(merged_names)"

    # The filename shape comes from the module, derived from the very options
    # that name these files — see SMITH_STATE_SUFFIX in default.nix. A
    # hardcoded glob is what once broke this: the paths became
    # <host>-network_devices.json while the reader still looked for
    # devices-*.json, and a host with a 90KB inventory reported nothing.
    {
      for f in "$SMITH_STATE_DIR"/*"$SMITH_STATE_SUFFIX"; do
        [ -e "$f" ] || continue
        host="$(basename "$f")"
        host="''${host%"$SMITH_STATE_SUFFIX"}"
        # A file caught mid-write by Syncthing is skipped rather than fatal;
        # the next run reads it whole.
        jq -c --arg h "$host" 'to_entries[] | .value + { mac: .key, host: $h }' "$f" 2>/dev/null || true
      done
    } | jq -c -s --argjson names "$names" '
      group_by(.mac) | map(
        (sort_by(.last_seen // "") | last) as $newest
        | {
            mac: .[0].mac,
            name: ($names[.[0].mac] // ""),
            # The address it had the last time it was seen, then the others
            # it has had, newest first: DHCP moves a device now and then.
            ip: ($newest.last_ip // ""),
            ips: (reduce (($newest.ips // []) + (map(.ips // []) | add // []))[] as $ip
                    ([]; if any(.[]; . == $ip) then . else . + [$ip] end)),
            first_seen: (map(.first_seen // empty) | min // ""),
            last_seen: (map(.last_seen // empty) | max // ""),
            joins: (map(.joins // 0) | add),
            last_host: ($newest.host // ""),
            wifi: ($newest.last_ssid // ""),
            # Every host that has seen it, the last one first, and on which
            # network each did ("unknown": not on Wi-Fi, so on a cable).
            seen_by: (sort_by(.last_seen // "") | reverse
                      | map({ host, last_seen: (.last_seen // ""), wifi: (.last_ssid // "") })),
            # Sightings per network, summed across every host that saw it.
            networks: (reduce (.[] | (.ssids // {}) | to_entries[]) as $e
                        ({}; .[$e.key] += $e.value))
          })
      | sort_by(.last_seen) | reverse'
  }

  # Lowercase anything shaped like a MAC address: the watcher records them
  # lowercase, and a name filed under the uppercase form would never match.
  normalize_mac() {
    if [[ "$1" =~ ^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$ ]]; then
      printf '%s' "''${1,,}" | tr '-' ':'
    else
      printf '%s' "$1"
    fi
  }

  # `matrix security network list [<filter>] [--json] [--no-pager]`
  cmd_network_list() {
    local filter="" json=0 pager=1 arg rows
    for arg in "$@"; do
      case "$arg" in
        --json) json=1 ;;
        --no-pager) pager=0 ;;
        -*) fail "unknown option for network list: $arg"; return 1 ;;
        *) filter="$arg" ;;
      esac
    done

    # The filter matches a mac, any address the device has had, its name, or
    # any network it was seen on — whatever is at hand when you go looking.
    rows="$(network_rows_json | jq -c --arg f "$filter" '
      ($f | ascii_downcase) as $want
      | map(select($want == ""
          or ([.mac, .name, .ip, .wifi] + .ips + (.networks | keys)
              | map(ascii_downcase) | any(contains($want)))))')"

    if [ "$json" -eq 1 ]; then
      jq '.' <<< "$rows"
      return 0
    fi

    # The list grows with every phone and guest that ever joined, so a person
    # reads it a screen at a time through more. The colors were switched on
    # when this started on a terminal, and more passes them through as they
    # are. -f leaves long rows to the terminal to wrap: more's own folding
    # counts the color codes as text and cuts them in half, which prints
    # stray "[0m" bits. A pipe or a file gets the table as it is.
    if [ "$pager" -eq 1 ] && [ -t 1 ]; then
      # `|| true`: quitting more early is the normal way out, not a failure.
      { network_table "$rows" "$filter" | more -f; } || true
    else
      network_table "$rows" "$filter"
    fi
  }

  # The device table of network list, from its rows as JSON.
  network_table() {
    local rows="$1" filter="$2"
    local mac name ip wifi first last joins networks name_role
    table_begin "network devices"
    table_columns mac name ip wifi "first seen" "last seen" seen networks
    table_align l l l l l l r l
    if [ -n "$filter" ]; then
      table_empty "no device matches \"$filter\"" muted
    else
      table_empty "no network devices seen yet" muted
    fi

    while IFS="$US" read -r mac name ip wifi first last joins networks; do
      [ -n "$mac" ] || continue
      # A named device is one someone has renamed; unnamed ones stay muted so
      # the named ones stand out.
      name_role=success
      [ "$name" = "-" ] && name_role=muted
      table_row \
        "$mac" \
        "$(cell "$name_role" "$name")" \
        "$ip" \
        "$(cell accent "$wifi")" \
        "$(relative_time "$first")" \
        "$(relative_time "$last")" \
        "$joins" \
        "$(cell dim "$networks")"
    done < <(jq -r '.[] | [
        .mac,
        (if .name == "" then "-" else .name end),
        (if .ip == "" then "-" else .ip end),
        (if .wifi == "" then "-" else .wifi end),
        .first_seen, .last_seen, (.joins | tostring),
        (.networks | to_entries | sort_by(-.value) | map("\(.key) x\(.value)") | join(", "))
      ] | join("\u001f")' <<< "$rows")

    table_end
  }

  # write_entry <file> <key> <object>: one entry in one of this host's own
  # files, with the time it was set, which is what decides between hosts.
  write_entry() {
    local path="$1" key="$2" value="$3" tmp
    ensure_json "$path" || return 1
    tmp="$(mktemp)"
    if ! jq --arg key "$key" --argjson value "$value" --arg at "$(date -Iseconds)" \
      '.[$key] = $value + { at: $at }' "$path" > "$tmp"; then
      rm -f "$tmp"
      fail "could not update $path"
      return 1
    fi
    # mktemp is 0600 and mv keeps the mode, so without this a rename made as
    # root leaves the file unreadable to the user who makes the next one.
    chmod 0664 "$tmp" 2>/dev/null
    mv "$tmp" "$path"
  }

  # Write one name into this host's names file. An empty name removes it.
  write_name() {
    local mac="$1" name="$2"
    write_entry "$SMITH_NAMES_PATH" "$mac" "$(jq -n --arg name "$name" '{ name: $name }')" || return 1
    if [ -n "$name" ]; then
      printf "%s%s%s -> %s%s%s\n" "$C_ACCENT" "$mac" "$C_RESET" "$C_SUCCESS" "$name" "$C_RESET"
    else
      printf "%s%s%s -> %sno name%s\n" "$C_ACCENT" "$mac" "$C_RESET" "$C_MUTED" "$C_RESET"
    fi
  }

  # `matrix security network rename [<mac> [<name>]]`
  #
  # With both, it just does it. Without a name it asks for one, offering the
  # current name; without a mac it first shows every saved device — named
  # ones included, so a name can be changed as easily as given — and asks
  # which. A name of "-" removes the name.
  cmd_network_rename() {
    local mac="" name="" have_name=0 arg rows current choice
    for arg in "$@"; do
      case "$arg" in
        -*) [ "$arg" = - ] || { fail "unknown option for network rename: $arg"; return 1; } ;;
      esac
    done
    if [ $# -ge 1 ]; then mac="$(normalize_mac "$1")"; fi
    if [ $# -ge 2 ]; then name="$2"; have_name=1; fi

    # The questions need a terminal; a script has to say what it means.
    if [ -z "$mac" ] && ! prompt_has_tty; then
      fail "no terminal to pick a device on; name one: matrix security network rename <mac> <name>"
      return 1
    fi
    if [ "$have_name" -eq 0 ] && ! prompt_has_tty; then
      fail "no terminal to ask for the name on: matrix security network rename $mac <name>"
      return 1
    fi

    if [ -z "$mac" ]; then
      rows="$(network_rows_json)"
      if [ "$(jq 'length' <<< "$rows")" = 0 ]; then
        fail "no devices seen yet, so there is nothing to rename"
        return 1
      fi

      # One line per device, columns padded so the menu reads as a table.
      local -a lines=()
      local w_mac w_name w_ip m n ip wifi last named
      w_mac="$(jq '[.[].mac | length] | max' <<< "$rows")"
      w_name="$(jq '[.[] | (if .name == "" then "-" else .name end) | length] | max' <<< "$rows")"
      w_ip="$(jq '[.[] | (if .ip == "" then "-" else .ip end) | length] | max' <<< "$rows")"
      while IFS="$US" read -r m n ip wifi last named; do
        [ -n "$m" ] || continue
        if [ "$named" = 1 ]; then n="$(cell success "$(_tbl_pad "$n" "$w_name" l)")"; else n="$(cell muted "$(_tbl_pad "$n" "$w_name" l)")"; fi
        lines+=("$(_tbl_pad "$m" "$w_mac" l)  $n  $(_tbl_pad "$ip" "$w_ip" l)  $(cell accent "$wifi")  $(cell dim "$(relative_time "$last")")")
      done < <(jq -r '.[] | [
          .mac,
          (if .name == "" then "-" else .name end),
          (if .ip == "" then "-" else .ip end),
          (if .wifi == "" then "-" else .wifi end),
          .last_seen,
          (if .name == "" then "0" else "1" end)
        ] | join("\u001f")' <<< "$rows")

      note "every device seen on the network, most recent first; named ones in green" >&2
      choice="$(prompt_choice "Which device" "''${lines[@]}")" || { note "nothing renamed"; return 1; }
      mac="$(jq -r --argjson i "$choice" '.[$i - 1].mac' <<< "$rows")"
    fi

    if [ "$have_name" -eq 0 ]; then
      current="$(merged_names | jq -r --arg m "$mac" '.[$m] // ""')"
      name="$(prompt_line "Name for $mac (- removes it)" "$current")" || { note "nothing renamed"; return 1; }
      if [ -z "$name" ]; then
        note "no name given; $mac stays unnamed"
        return 0
      fi
      if [ "$name" = "$current" ]; then
        note "$mac keeps its name: $name"
        return 0
      fi
    fi

    [ "$name" = - ] && name=""
    write_name "$mac" "$name"
  }

  # The Wi-Fi networks you trust, as { "<wifi>": true or false }: each host
  # writes only its own file and the newest mark wins, as with the names.
  trusted_wifi() {
    local f
    {
      for f in "$SMITH_STATE_DIR"/*"$SMITH_WIFI_SUFFIX"; do
        [ -e "$f" ] || continue
        jq -c 'select(type == "object")' "$f" 2>/dev/null || true
      done
    } | jq -c -s '
      map(to_entries) | add // []
      | group_by(.key)
      | map({ key: .[0].key, value: (sort_by(.value.at // "") | last | .value.trusted == true) })
      | from_entries'
  }

  # Every Wi-Fi a device was seen on, and every one marked, last used first.
  wifi_rows_json() {
    network_rows_json | jq -c --argjson trusted "$(trusted_wifi)" '
      . as $rows
      | (([$rows[].networks | keys[]] + ($trusted | keys)) | unique) - ["unknown"]
      | map(. as $wifi
          | [$rows[].seen_by[] | select(.wifi == $wifi)] as $seen
          | {
              wifi: $wifi,
              trusted: ($trusted[$wifi] // false),
              devices: ([$rows[] | select(.networks[$wifi])] | length),
              hosts: ([$seen[].host] | unique),
              last_seen: ([$seen[].last_seen] | max // "")
            })
      | sort_by(.last_seen) | reverse'
  }

  # `matrix security network wifi [--json]`
  cmd_network_wifi() {
    local rows wifi trusted devices hosts last
    case "''${1:-}" in
      "" | --json) ;;
      *) fail "unknown option for network wifi: $1"; return 1 ;;
    esac
    rows="$(wifi_rows_json)"
    if [ "''${1:-}" = --json ]; then
      jq '.' <<< "$rows"
      return 0
    fi
    table_begin "wi-fi networks"
    table_columns wifi trusted devices "seen by" "last seen"
    table_align l l r l l
    table_empty "no Wi-Fi seen yet" muted
    while IFS="$US" read -r wifi trusted devices hosts last; do
      [ -n "$wifi" ] || continue
      if [ "$trusted" = true ]; then trusted="$(cell success yes)"; else trusted="$(cell muted no)"; fi
      table_row "$(cell accent "$wifi")" "$trusted" "$devices" "$hosts" "$(relative_time "$last")"
    done < <(jq -r '.[] | [.wifi, (.trusted | tostring), (.devices | tostring), (.hosts | join(", ")), .last_seen]
                    | join("\u001f")' <<< "$rows")
    table_end
    note "matrix security network trust marks one as yours, untrust takes it back"
  }

  # `matrix security network trust [<wifi>]`, and untrust: with a name it just
  # does it (a Wi-Fi not seen yet too), without one it asks which.
  cmd_network_trust() {
    local trust="$1" verb=trust wifi rows choice name hosts last
    shift
    [ "$trust" = true ] || verb=untrust
    # The rest of the line: a name with spaces needs no quotes.
    wifi="$*"
    case "$wifi" in
      -*) fail "unknown option for network $verb: $1"; return 1 ;;
    esac
    if [ -z "$wifi" ]; then
      if ! prompt_has_tty; then
        fail "no terminal to pick a Wi-Fi on; name one: matrix security network $verb <wifi>"
        return 1
      fi
      rows="$(wifi_rows_json | jq -c --argjson trust "$trust" 'map(select(.trusted != $trust))')"
      if [ "$(jq 'length' <<< "$rows")" = 0 ]; then
        note "no Wi-Fi to $verb; name one: matrix security network $verb <wifi>"
        return 0
      fi
      local -a lines=()
      while IFS="$US" read -r name hosts last; do
        lines+=("$(cell accent "$name")  $(cell dim "''${hosts:+$hosts, }$(relative_time "$last")")")
      done < <(jq -r '.[] | [.wifi, (.hosts | join(", ")), .last_seen] | join("\u001f")' <<< "$rows")
      choice="$(prompt_choice "Which Wi-Fi to $verb" "''${lines[@]}")" || { note "nothing changed"; return 1; }
      wifi="$(jq -r --argjson i "$choice" '.[$i - 1].wifi' <<< "$rows")"
    fi
    write_entry "$SMITH_WIFI_PATH" "$wifi" "{ \"trusted\": $trust }" || return 1
    if [ "$trust" = true ]; then
      printf '%s%s%s is trusted\n' "$C_ACCENT" "$wifi" "$C_RESET"
    else
      printf '%s%s%s is not trusted any more\n' "$C_ACCENT" "$wifi" "$C_RESET"
    fi
  }

  # ====================================================================
  # shield — how exposed this host is
  # ====================================================================
  #
  # SHIELD_JSON is what this host declared, baked from the NixOS options at
  # build time: the firewall's allowed ports and trusted interfaces, the SSH
  # server's settings, which watchers and services are switched on, the ports
  # containers publish. The running system is asked the rest — what is
  # listening, what is up, who logged in — and the two are compared. Reading
  # the live firewall rules or `sshd -T` would need root; the declaration is
  # right here, and it is what a rebuild puts back anyway.

  shield_cfg() { jq -r "$1" "$SHIELD_JSON"; }

  # Can this user read the system journal, where sshd's and sudo's records
  # are? wheel and systemd-journal can; anyone else gets only their own
  # entries, with no error to say so.
  journal_readable() {
    [ -n "$(journalctl --system -n 1 -q -o cat --no-pager 2>/dev/null || true)" ]
  }

  # "7d", "-7d", "24h", "30m", or anything `date -d` reads -> epoch seconds.
  since_epoch() {
    local when="$1" n
    when="''${when#-}"
    if [[ "$when" =~ ^([0-9]+)([smhdw])$ ]]; then
      n="''${BASH_REMATCH[1]}"
      case "''${BASH_REMATCH[2]}" in
        m) n=$((n * 60)) ;;
        h) n=$((n * 3600)) ;;
        d) n=$((n * 86400)) ;;
        w) n=$((n * 604800)) ;;
      esac
      printf '%s' $(( $(date +%s) - n ))
      return 0
    fi
    if ! date -d "$1" +%s 2>/dev/null; then
      fail "cannot read --since $1 (try 7d, 24h or 2026-10-01)"
      return 1
    fi
  }

  # --- ports ----------------------------------------------------------------

  # Ports Docker publishes, from the containers this host declares and, when
  # this user may ask it, from Docker itself. They matter here because they
  # skip the firewall: Docker forwards them before the firewall's own chain
  # ever sees the packet, so a published port is open whatever the firewall
  # says.
  shield_published() {
    local live=""
    if command -v docker >/dev/null 2>&1; then
      live="$(timeout 5 docker ps --format '{{.Names}}{{"\t"}}{{.Ports}}' 2>/dev/null || true)"
    fi
    jq -n -c --slurpfile cfg "$SHIELD_JSON" --arg live "$live" '
      # "[ip:]host:container[/proto]", as oci-containers writes them.
      def declared($n):
        split("/") as $pp
        | ($pp[0] | split(":")) as $parts
        | (if ($parts | length) == 3 then { ip: $parts[0], port: $parts[1] }
           elif ($parts | length) == 2 then { ip: "0.0.0.0", port: $parts[0] }
           else empty end)
        | { name: $n, proto: ($pp[1] // "tcp"), ip: (if .ip == "" then "0.0.0.0" else .ip end),
            port: (.port | tonumber? // empty) };
      [ ($cfg[0].containers[]? | .name as $n | .ports[]? | declared($n)),
        ($live | split("\n")[] | select(. != "") | split("\t") as $f
          | ($f[1] // "") | split(", ")[] | select(test("->"))
          | capture("^(?<ip>.*):(?<port>[0-9]+)->[0-9]+/(?<proto>[a-z]+)$")
          | { name: $f[0], proto: .proto, ip: (.ip | ltrimstr("[") | rtrimstr("]")),
              port: (.port | tonumber) }) ]
      | unique_by([.proto, .port, .ip])'
  }

  # Every listening socket, one JSON object each, with what it is bound to
  # and whether something outside this machine can reach it:
  #
  #   scope    local (loopback), tailnet, bridge (a VM or container bridge on
  #            this machine), lan (one network's address), all (every
  #            interface)
  #   open     reachable from outside the tailnet
  #   verdict  the same, in words
  #   reach    the network cards it answers on: lo, tailscale0, wlp0s20f3…,
  #            or "every card"
  #
  # UDP sockets on temporary ports that the firewall does not let in are
  # client sockets (lookups, discovery replies), not services; they carry
  # client=true so the table can leave them out.
  shield_ports_json() {
    local sockets addrs published
    # -p names the process when this user owns it (every one of them as root).
    sockets="$(ss -H -tulnp 2>/dev/null || ss -H -tuln 2>/dev/null || true)"
    addrs="$(ip -j addr show 2>/dev/null || true)"
    jq -e 'type == "array"' <<< "$addrs" >/dev/null 2>&1 || addrs='[]'
    published="$(shield_published)"

    printf '%s\n' "$sockets" | jq -R -s -c \
      --slurpfile cfg "$SHIELD_JSON" --argjson addrs "$addrs" --argjson pub "$published" '
      $cfg[0].firewall as $fw
      | def listed($p; $ports; $ranges):
          any(($ports // [])[]; . == $p) or any(($ranges // [])[]; .from <= $p and $p <= .to);
        def allowed($proto; $p; $rules):
          if $proto == "tcp" then listed($p; $rules.allowedTCPPorts; $rules.allowedTCPPortRanges)
          else listed($p; $rules.allowedUDPPorts; $rules.allowedUDPPortRanges) end;
        def tailnet_ip:
          test("^100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.") or (ascii_downcase | startswith("fd7a:115c:a1e0:"));
        def loopback_ip: startswith("127.") or . == "::1" or startswith("::ffff:127.");
        def iface_of($ip): first($addrs[] | select(any(.addr_info[]?; .local == $ip)) | .ifname) // "";
        def bridge($dev): $dev | test("^(virbr|docker|br-|veth|lxcbr|vnet)");

      split("\n") | map(select(test("\\S")))
      | map(
          split(" ") | map(select(. != "")) as $f
          | ($f[4] | capture("^(?<addr>.*):(?<port>[0-9]+|\\*)$")) as $local
          | ($local.addr | capture("^\\[?(?<ip>[^\\]%]*)\\]?(%(?<dev>.*))?$")) as $a
          | ($local.port | tonumber? // 0) as $port
          | ($f[0]) as $proto
          | ($a.ip | ltrimstr("::ffff:")) as $ip
          | (if $a.dev then $a.dev
             elif ($ip == "*" or $ip == "0.0.0.0" or $ip == "::") then ""
             else iface_of($a.ip) end) as $dev
          | (if ($ip | loopback_ip) then "local"
             elif ($ip | tailnet_ip) or ($dev != "" and any($fw.trustedInterfaces[]?; . == $dev) and ($dev | test("^tailscale"))) then "tailnet"
             elif $dev != "" and bridge($dev) then "bridge"
             elif ($ip | test("^(22[4-9]|23[0-9])\\.")) or ($ip | ascii_downcase | startswith("ff")) then "all"
             elif $ip == "*" or $ip == "0.0.0.0" or $ip == "::" then (if $dev != "" then "lan" else "all" end)
             else "lan" end) as $scope
          | ([$fw.interfaces // {} | to_entries[] | select(allowed($proto; $port; .value)) | .key]) as $on
          | ([$pub[] | select(.proto == $proto and .port == $port and (.ip | loopback_ip | not))] | first) as $docker
          | {
              proto: $proto,
              address: $local.addr,
              port: $port,
              # ss gives the 15-character kernel name of a process, and NixOS
              # wrappers are called .<name>-wrapped: .kdeconnectd-wr is kdeconnectd.
              process: (($f[6] // "") | capture("\"(?<p>[^\"]+)\"").p // ""
                        | if startswith(".") then ltrimstr(".") | sub("-w(r(a(p(p(e(d)?)?)?)?)?)?$"; "") else . end),
              scope: $scope,
              device: $dev
            }
          | if $scope == "local" then . + { open: false, verdict: "this machine only" }
            elif $scope == "tailnet" then . + { open: false, verdict: "tailnet only" }
            elif $scope == "bridge" then . + { open: false, verdict: "\($dev) only (VMs or containers here)" }
            elif $docker != null and ($cfg[0].dockerTailnetOnly // false) then . + { open: false, verdict: "tailnet and containers only: published by Docker (\($docker.name)), its other networks closed" }
            elif $docker != null then . + { open: true, verdict: "open: published by Docker (\($docker.name)), past the firewall" }
            elif ($fw.enable | not) then . + { open: true, verdict: "open: the firewall is off" }
            elif allowed($proto; $port; $fw) then . + { open: true, verdict: "open: the firewall allows it" }
            elif ($on | length) > 0 then . + { open: (any($on[]; . as $i | any($fw.trustedInterfaces[]?; . == $i) | not)),
                                               verdict: "open on \($on | join(", ")) only" }
            elif ($fw.trustedInterfaces | length) > 0 then . + { open: false, verdict: "blocked: only \($fw.trustedInterfaces | join(", ")) gets through" }
            else . + { open: false, verdict: "blocked by the firewall" } end
          | .reach = (if .scope == "local" then ["lo"]
                      elif $dev != "" then [$dev]
                      elif $docker != null and ($cfg[0].dockerTailnetOnly // false) then ["tailscale0", "docker0", "br-+"]
                      elif $docker != null or ($fw.enable | not) or allowed($proto; $port; $fw) then ["every card"]
                      else ((($fw.trustedInterfaces // []) + $on) | unique) end)
          | .client = (.proto == "udp" and (.open | not) and .port >= 32768 and .scope != "local")
        )
      # One row per service, not per socket: the IPv4 and IPv6 sockets of one
      # server say the same thing twice.
      | group_by([.proto, .port, .scope, .verdict, .process])
      | map(.[0] + { address: (map(.address) | unique | join(", ")) })
      | sort_by([(.open | not), .proto, .port])'
  }

  # `matrix security shield port [--all] [--json]`
  cmd_shield_port() {
    local json=0 all=0 arg ports
    for arg in "$@"; do
      case "$arg" in
        --json) json=1 ;;
        --all) all=1 ;;
        *) fail "unknown argument for shield port: $arg"; return 1 ;;
      esac
    done

    ports="$(shield_ports_json)"
    if [ "$json" -eq 1 ]; then
      jq '.' <<< "$ports"
      return 0
    fi

    local proto address port process scope verdict open role hidden
    hidden="$(jq '[.[] | select(.client)] | length' <<< "$ports")"
    [ "$all" -eq 1 ] && hidden=0

    table_begin "listening on $CURRENT_HOST"
    table_columns "" proto port address process reach
    table_align l l r l l l
    table_empty "nothing is listening" success
    while IFS="$US" read -r proto port address process scope verdict open; do
      [ -n "$proto" ] || continue
      if [ "$open" = true ]; then
        table_row "$(cell warning "●")" "$proto" "$(cell bold "$port")" "$address" "$process" "$(cell warning "$verdict")"
      else
        role=success
        [ "$scope" = local ] && role=muted
        table_row "$(cell "$role" "○")" "$proto" "$port" "$(cell dim "$address")" "$process" "$(cell "$role" "$verdict")"
      fi
    done < <(jq -r --argjson all "$all" '.[] | select($all == 1 or (.client | not))
        | [.proto, (.port | tostring), .address, (if .process == "" then "-" else .process end),
           .scope, .verdict, (.open | tostring)] | join("\u001f")' <<< "$ports")
    table_end

    [ "$hidden" -gt 0 ] && note "$hidden UDP client socket(s) on temporary ports not shown (--all shows them)"
    [ "$(id -u)" -eq 0 ] || note "process names are shown for $(id -un)'s own programs only; as root, for all of them"
    return 0
  }

  # --- logins ---------------------------------------------------------------

  # sshd's records since an epoch: from the journal, or — for a user who
  # cannot read sshd's records — from the copy matrix-logger keeps of them
  # (its "login" log), which every record type below has the same text in.
  ssh_records() {
    local since="$1"
    if journal_readable; then
      # sshd-session and sshd-auth are where OpenSSH 9.8 and later log; plain
      # sshd is the listener, and what older releases used for everything.
      journalctl --since "@$since" -o json --no-pager -q \
        -t sshd -t sshd-session -t sshd-auth 2>/dev/null || true
    elif [ -n "$LOGIN_LOG_FILE" ] && [ -r "$LOGIN_LOG_FILE" ]; then
      cat "$LOGIN_LOG_FILE.1" "$LOGIN_LOG_FILE" 2>/dev/null || true
    else
      return 1
    fi
  }

  # Where an address is, for the jq programs below: loopback, tailnet
  # (100.64.0.0/10), lan (private ranges) or outside.
  JQ_CLASS='
      def class:
        if startswith("127.") or . == "::1" or startswith("::ffff:127.") then "loopback"
        elif test("^100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.") or (ascii_downcase | startswith("fd7a:115c:a1e0:")) then "tailnet"
        elif test("^(10\\.|192\\.168\\.|169\\.254\\.|172\\.(1[6-9]|2[0-9]|3[01])\\.)") or (ascii_downcase | test("^(fe80|fc|fd)")) then "lan"
        else "outside" end;
  '

  # SSH login attempts since an epoch, grouped by where they came from:
  #
  #   { ip, class, accepted, failed, invalid, probes, users, first, last }
  #
  # One attempt is one connection, whatever it logged: "Invalid user x" and
  # "Connection closed by invalid user x" are the same attempt, so records are
  # first grouped by address and port and each connection counts once, as the
  # furthest it got — accepted, then failed (a real user, wrong key or
  # password), then invalid (no such user), then probe (gone before giving a
  # user name: scanners, and port checks).
  #
  ssh_attempts_json() {
    local since="$1" records
    if ! records="$(ssh_records "$since")"; then
      printf 'null'
      return 0
    fi
    printf '%s\n' "$records" | jq -c -s --argjson since "$since" "$JQ_CLASS"'
      def epoch:
        if .__REALTIME_TIMESTAMP then (.__REALTIME_TIMESTAMP | tonumber / 1000000 | floor)
        elif .epoch then (.epoch | tonumber)
        else 0 end;
      def text: (.MESSAGE // .log // "") | if type == "string" then . else "" end;
      def rank: { accepted: 3, failed: 2, invalid: 1, probe: 0 }[.kind];
      [ .[] | select(type == "object") | { t: epoch, m: text } | select(.t >= $since)
        | .t as $t | .m as $m
        | (if ($m | test("^Accepted ")) then
             ($m | capture("^Accepted \\S+ for (?<user>\\S+) from (?<ip>\\S+) port (?<port>[0-9]+)") | . + { kind: "accepted" })
           elif ($m | test("^Failed \\S+ for invalid user ")) then
             ($m | capture("^Failed \\S+ for invalid user (?<user>.*) from (?<ip>\\S+) port (?<port>[0-9]+)") | . + { kind: "invalid" })
           elif ($m | test("^Failed ")) then
             ($m | capture("^Failed \\S+ for (?<user>\\S+) from (?<ip>\\S+) port (?<port>[0-9]+)") | . + { kind: "failed" })
           elif ($m | test("^Invalid user ")) then
             ($m | capture("^Invalid user (?<user>.*) from (?<ip>\\S+) port (?<port>[0-9]+)") | . + { kind: "invalid" })
           elif ($m | test("^(Connection closed|Connection reset|Disconnected from) by invalid user |^Disconnected from invalid user ")) then
             ($m | capture("invalid user (?<user>.*) (?<ip>[0-9a-fA-F.:]+) port (?<port>[0-9]+)") | . + { kind: "invalid" })
           elif ($m | test("^(Connection closed|Connection reset) by authenticating user |^Disconnected from authenticating user ")) then
             ($m | capture("authenticating user (?<user>\\S+) (?<ip>[0-9a-fA-F.:]+) port (?<port>[0-9]+)") | . + { kind: "failed" })
           elif ($m | test("maximum authentication attempts exceeded for ")) then
             ($m | capture("exceeded for (invalid user )?(?<user>\\S+) from (?<ip>\\S+) port (?<port>[0-9]+)") | . + { kind: "failed" })
           elif ($m | test("\\[preauth\\]$|^Unable to negotiate with |^banner exchange: |^Did not receive identification string from |^Timeout before authentication for ")) then
             ($m | capture("(?<ip>[0-9]+(\\.[0-9]+){3}|[0-9a-fA-F]*:[0-9a-fA-F:]+) port (?<port>[0-9]+)") | { ip, port, user: "", kind: "probe" })
           else empty end)
        | { t: $t, ip: .ip, port: (.port | tonumber), user: (.user // ""), kind: .kind } ]
      | group_by([.ip, .port, (.t / 3600 | floor)])
      | map(max_by(rank) + { t: (map(.t) | max) })
      | group_by(.ip)
      | map({
          ip: .[0].ip,
          class: (.[0].ip | class),
          accepted: (map(select(.kind == "accepted")) | length),
          failed: (map(select(.kind == "failed")) | length),
          invalid: (map(select(.kind == "invalid")) | length),
          probes: (map(select(.kind == "probe")) | length),
          users: (map(.user | select(. != "")) | unique),
          first: (map(.t) | min),
          last: (map(.t) | max)
        })
      | sort_by([(.class != "outside"), -.last])'
  }

  # Parse --json and --since for the commands that take them.
  SHIELD_JSON_OUT=0
  SHIELD_SINCE="7d"
  shield_options() {
    local cmd="$1"; shift
    while [ $# -gt 0 ]; do
      case "$1" in
        --json) SHIELD_JSON_OUT=1 ;;
        --since) [ -n "''${2:-}" ] || { fail "--since needs a time, like 7d or 2026-10-01"; return 1; }
                 SHIELD_SINCE="$2"; shift ;;
        --since=*) SHIELD_SINCE="''${1#--since=}" ;;
        *) fail "unknown argument for shield $cmd: $1"; return 1 ;;
      esac
      shift
    done
  }

  # `matrix security shield login [--since 7d] [--json]`
  cmd_shield_login() {
    shield_options login "$@" || return 1
    local since attempts
    since="$(since_epoch "$SHIELD_SINCE")" || return 1
    attempts="$(ssh_attempts_json "$since")"

    if [ "$attempts" = null ]; then
      fail "cannot read sshd's records: the journal is not readable for $(id -un) and no login log is kept here"
      note "members of the wheel or systemd-journal group can read it; or add a \"login\" logger target (matrix.machine.logs.loggerTargets in the host file)"
      return 1
    fi

    if [ "$SHIELD_JSON_OUT" -eq 1 ]; then
      jq --argjson since "$since" '{ since: ($since | todate), sources: . }' <<< "$attempts"
      return 0
    fi

    local ip class accepted failed invalid probes users last role
    table_begin "ssh logins on $CURRENT_HOST since $(date -d "@$since" '+%d %b %H:%M')"
    table_columns source from accepted failed "no such user" probes "users tried" "last seen"
    table_align l l r r r r l l
    table_empty "no SSH connections at all" success
    while IFS="$US" read -r ip class accepted failed invalid probes users last; do
      [ -n "$ip" ] || continue
      # Outside is the class worth reading first, and red when it tried a
      # password or a user; the tailnet and the LAN are this repo's own.
      role=muted
      case "$class" in
        outside)
          if [ "$failed" -gt 0 ] || [ "$invalid" -gt 0 ]; then role=error; else role=warning; fi ;;
        lan) role=accent ;;
        tailnet) role=info ;;
      esac
      table_row \
        "$(cell "$role" "$ip")" \
        "$(cell "$role" "$class")" \
        "$(if [ "$accepted" -gt 0 ]; then cell success "$accepted"; else printf '%s' 0; fi)" \
        "$(if [ "$failed" -gt 0 ]; then cell error "$failed"; else printf '%s' 0; fi)" \
        "$(if [ "$invalid" -gt 0 ]; then cell error "$invalid"; else printf '%s' 0; fi)" \
        "$probes" \
        "$(truncate_tail "$users" 40)" \
        "$(relative_time "@$last")"
    done < <(jq -r '.[] | [.ip, .class, (.accepted | tostring), (.failed | tostring),
        (.invalid | tostring), (.probes | tostring),
        (if (.users | length) == 0 then "-" else (.users | join(", ")) end),
        (.last | tostring)] | join("\u001f")' <<< "$attempts")
    table_end

    local outside outside_bad
    outside="$(jq '[.[] | select(.class == "outside")] | length' <<< "$attempts")"
    outside_bad="$(jq '[.[] | select(.class == "outside") | .failed + .invalid] | add // 0' <<< "$attempts")"
    if [ "$outside" -eq 0 ]; then
      printf '%s\n' "$(cell success "nothing from outside the tailnet and the local network")"
    else
      printf '%s\n' "$(cell warning "$outside address(es) from outside; $outside_bad failed or unknown-user attempt(s) between them")"
    fi
  }

  # --- knocks ---------------------------------------------------------------

  # Connections turned away since an epoch, by where they came from:
  #
  #   { ip, class, via, links: [{ via, dst, srcMac?, dstMac? }],
  #     count, ports: [{ proto, port, count }], first, last }
  #
  # Two walls turn them away, and each writes it down:
  #
  #   the firewall   "refused connection: IN=wlp0s20f3 … SRC=192.0.2.7 …
  #                  PROTO=TCP … DPT=23" from the kernel, for the first packet
  #                  of each TCP connection
  #                  (networking.firewall.logRefusedConnections, which
  #                  ./default.nix switches on)
  #   Tailscale      "Drop: TCP{100.64.0.14:40000 > 100.64.0.11:2422} 60 no
  #                  rules matched" from tailscaled, for a machine the
  #                  tailnet's access rules keep out. It never gets as far as
  #                  the firewall. A burst is logged in part.
  knocks_json() {
    {
      journalctl --since "@$1" -o json --output-fields=MESSAGE --no-pager -q \
        _TRANSPORT=kernel --grep 'refused connection: ' 2>/dev/null || true
      journalctl --since "@$1" -o json --output-fields=MESSAGE --no-pager -q \
        -u tailscaled.service --grep 'Drop: (TCP|UDP)' 2>/dev/null || true
    } | jq -c -s "$JQ_CLASS"'
        # Some kernels print named MAC fields, others the Ethernet header
        # (destination first). A routed packet carries the previous hop.
        def macs:
          "(?:[0-9a-f]{2}:){5}[0-9a-f]{2}" as $mac
          | (capture(" MAC=(?<dstMac>\($mac)):(?<srcMac>\($mac))(?:[: ]|$)"; "i")
             // capture(" MACSRC=(?<srcMac>\($mac)) MACDST=(?<dstMac>\($mac))(?: |$)"; "i")
             // {})
          | map_values(ascii_downcase);
        [ .[] | ((.__REALTIME_TIMESTAMP // "0") | tonumber / 1000000 | floor) as $t
          | (.MESSAGE // "" | if type == "string" then . else "" end)
          | . as $line
          | ((capture("refused connection: IN=(?<via>\\S*) .*SRC=(?<ip>\\S+) .*PROTO=(?<proto>\\S+) .*DPT=(?<port>[0-9]+)")
              | . + (($line | capture(" DST=(?<dst>[0-9a-fA-F.:]+) ")) // {})
              | . + ($line | macs)),
             (capture("Drop: (?<proto>TCP|UDP)\\{\\[?(?<ip>[0-9a-fA-F.:]+?)\\]?:[0-9]+ > \\[?(?<dst>[0-9a-fA-F.:]+?)\\]?:(?<port>[0-9]+)\\}") | . + { via: "tailscale0" }))
          | . + { t: $t } ]
        | group_by(.ip)
        | map({
            ip: .[0].ip,
            class: (.[0].ip | class),
            via: (map(.via) | unique),
            links: (map({via, dst, srcMac, dstMac} | with_entries(select(.value != null))) | unique),
            count: length,
            ports: (group_by([.proto, .port])
                    | map({ proto: (.[0].proto | ascii_downcase), port: (.[0].port | tonumber), count: length })
                    | sort_by([-.count, .port])),
            first: (map(.t) | min),
            last: (map(.t) | max)
          })
        | sort_by(-.last)'
  }

  # `matrix security shield knock [--since 7d] [--json]` — who was turned
  # away, and at which ports.
  cmd_shield_knock() {
    shield_options knock "$@" || return 1
    local since knocks logged
    since="$(since_epoch "$SHIELD_SINCE")" || return 1
    if ! journal_readable; then
      fail "cannot read the firewall's records: the system journal is not readable for $(id -un)"
      note "members of the wheel or systemd-journal group can read it"
      return 1
    fi
    logged="$(shield_cfg '.firewall.logRefused // false')"
    knocks="$(knocks_json "$since")"

    if [ "$SHIELD_JSON_OUT" -eq 1 ]; then
      jq --argjson since "$since" --argjson logged "$logged" \
        '{ since: ($since | todate), logged: $logged, sources: . }' <<< "$knocks"
      return 0
    fi

    local ip class via count ports last role
    table_begin "turned away by $CURRENT_HOST since $(date -d "@$since" '+%d %b %H:%M')"
    table_columns source from through times ports "last seen"
    table_align l l l r l l
    table_empty "nobody knocked" success
    while IFS="$US" read -r ip class via count ports last; do
      [ -n "$ip" ] || continue
      role=warning
      [ "$class" = outside ] && role=error
      table_row "$(cell "$role" "$ip")" "$(cell "$role" "$class")" "$via" "$count" \
        "$(truncate_tail "$ports" 40)" "$(relative_time "@$last")"
    done < <(jq -r '.[] | [.ip, .class, (.via | join(", ")), (.count | tostring),
        (.ports | map("\(.proto) \(.port)" + (if .count > 1 then " x\(.count)" else "" end)) | join(", ")),
        (.last | tostring)] | join("\u001f")' <<< "$knocks")
    table_end
    [ "$logged" = true ] || note "the firewall here does not log what it refuses (networking.firewall.logRefusedConnections)"
    return 0
  }

  # --- sessions -------------------------------------------------------------

  # `matrix security shield sessions [--json]` — who is logged in right now.
  cmd_shield_sessions() {
    shield_options sessions "$@" || return 1
    local list id sessions
    list="$(loginctl list-sessions --json=short 2>/dev/null || true)"
    if ! jq -e 'type == "array"' <<< "$list" >/dev/null 2>&1; then
      # An older loginctl without --json: its own table is still the answer.
      loginctl list-sessions
      return 0
    fi

    # The service manager's own sessions (class manager) are not logins.
    sessions="$(jq -r '.[] | select((.class // "") | startswith("manager") | not) | .session' <<< "$list" \
      | while read -r id; do
          [ -n "$id" ] || continue
          loginctl show-session "$id" -p Id -p Name -p Remote -p RemoteHost -p Service \
            -p Type -p Class -p TTY -p Seat -p Timestamp -p State 2>/dev/null \
            | jq -R -s -c 'split("\n") | map(select(test("=")) | capture("^(?<key>[^=]+)=(?<value>.*)$")) | from_entries'
        done | jq -s -c '.')"

    if [ "$SHIELD_JSON_OUT" -eq 1 ]; then
      jq '.' <<< "$sessions"
      return 0
    fi

    local sid user from how since state
    table_begin "logged in to $CURRENT_HOST"
    table_columns session user from how since state
    table_empty "nobody is logged in" success
    while IFS="$US" read -r sid user from how since state; do
      [ -n "$sid" ] || continue
      table_row "$sid" "$(cell bold "$user")" "$from" "$(cell dim "$how")" "$(relative_time "$since")" \
        "$(if [ "$state" = active ]; then cell success "$state"; else cell muted "$state"; fi)"
    done < <(jq -r '.[] | select(.Id) | [.Id, .Name,
        (if .Remote == "yes" then "\(.RemoteHost // "?") (remote)"
         elif (.Seat // "") != "" then "\(.Seat)\(if (.TTY // "") != "" then " on \(.TTY)" else "" end)"
         elif (.TTY // "") != "" then .TTY
         else "local" end),
        ([.Service, .Type] | map(select(. != null and . != "")) | join(", ")),
        (.Timestamp // ""), (.State // "")] | join("\u001f")' <<< "$sessions")
    table_end
  }

  # --- sudo -----------------------------------------------------------------

  # Keep the start of an over-long command line: the program is there, and
  # the arguments are the part that can go.
  keep_start() {
    if [ "''${#1}" -gt "$2" ]; then printf '%s…' "''${1:0:$(($2 - 1))}"; else printf '%s' "$1"; fi
  }

  # `matrix security shield sudo [--since 7d] [--json]` — what was run as
  # root, and what sudo refused.
  cmd_shield_sudo() {
    shield_options sudo "$@" || return 1
    local since uses
    since="$(since_epoch "$SHIELD_SINCE")" || return 1
    if ! journal_readable; then
      fail "cannot read sudo's records: the system journal is not readable for $(id -un)"
      note "members of the wheel or systemd-journal group can read it"
      return 1
    fi

    # sudo writes one line per command — "user : TTY=… ; PWD=… ; USER=root ;
    # COMMAND=…" — and puts the reason first when it refused ("3 incorrect
    # password attempts ; TTY=…"). A wrong password that was then typed right
    # leaves only PAM's line, which is counted too.
    uses="$(journalctl --since "@$since" -o json --no-pager -q -t sudo 2>/dev/null \
      | jq -c -s '
        [ .[] | (.MESSAGE // "") as $m
          | (.__REALTIME_TIMESTAMP | tonumber / 1000000 | floor) as $t
          | ( ($m | capture("^\\s*(?<user>\\S+) : ((?<problem>[^;]*?) ; )?TTY=[^;]* ; PWD=[^;]* ; USER=(?<as>[^;]*?) ; (\\S+=[^;]* ; )*COMMAND=(?<command>.*)$")
               | { t: $t, user, as, command, ok: (.problem == null), problem: (.problem // "") }),
              ($m | capture("^pam_unix\\(sudo:auth\\): authentication failure;.* ruser=(?<user>\\S*)")
               | { t: $t, user, as: "", command: "", ok: false, problem: "wrong password" }) ) ]
        | sort_by(-.t)')"

    if [ "$SHIELD_JSON_OUT" -eq 1 ]; then
      jq --argjson since "$since" '{ since: ($since | todate), uses: . }' <<< "$uses"
      return 0
    fi

    local t user as ok problem command
    table_begin "sudo on $CURRENT_HOST since $(date -d "@$since" '+%d %b %H:%M')"
    table_columns when user as result command
    table_empty "sudo was not used" success
    while IFS="$US" read -r t user as ok problem command; do
      [ -n "$t" ] || continue
      if [ "$ok" = true ]; then
        table_row "$(relative_time "@$t")" "$user" "$as" "$(cell success "ran")" "$(keep_start "$command" 70)"
      else
        table_row "$(relative_time "@$t")" "$user" "$as" "$(cell error "$problem")" "$(keep_start "$command" 70)"
      fi
    # The program by its name rather than its store path: the path is the
    # same /run/current-system/sw/bin/ on every line and says nothing.
    done < <(jq -r '.[:50][] | [(.t | tostring), .user, (if .as == "" then "-" else .as end),
        (.ok | tostring), .problem,
        (if .command == "" then "-"
         else (.command | capture("^(?<prog>\\S+)(?<rest>.*)$") | (.prog | split("/") | last) + .rest) end)
      ] | join("\u001f")' <<< "$uses")
    table_end

    local total refused
    total="$(jq 'length' <<< "$uses")"
    refused="$(jq '[.[] | select(.ok | not)] | length' <<< "$uses")"
    [ "$total" -gt 50 ] && note "the 50 newest of $total are shown (--json has them all)"
    if [ "$refused" -gt 0 ]; then
      printf '%s\n' "$(cell warning "$refused refused or failed attempt(s)")"
    fi
    return 0
  }


  # --- system ---------------------------------------------------------------

  # How safe the machine itself is, apart from its network: whether its disk is
  # encrypted, whether it boots only signed code, how old its system is,
  # whether it waits for a reboot, who may become root without a password,
  # which accounts can log in, and the antivirus. One JSON object.
  shield_system_json() {
    local root_src chain encrypted="unknown" sb="unknown" efivar booted current reboot=false
    local version pkgdate="" gen_link gen_time="" sudo_rules="" accounts clam_db="" found=""
    root_src="$(findmnt -n -o SOURCE / 2>/dev/null || true)"
    if [ -n "$root_src" ]; then
      chain="$(lsblk -n -s -o TYPE "$root_src" 2>/dev/null || true)"
      if [ -n "$chain" ]; then
        if grep -qx crypt <<< "$chain"; then encrypted=true; else encrypted=false; fi
      fi
    fi
    efivar="$(find /sys/firmware/efi/efivars -maxdepth 1 -name 'SecureBoot-*' 2>/dev/null | head -n 1)"
    if [ -n "$efivar" ]; then
      case "$(od -An -t u1 -j 4 -N 1 "$efivar" 2>/dev/null | tr -d ' ')" in
        1) sb=on ;; 0) sb=off ;;
      esac
    elif [ ! -d /sys/firmware/efi ]; then
      sb="no UEFI"
    fi
    for part in kernel initrd kernel-modules; do
      booted="$(readlink -f "/run/booted-system/$part" 2>/dev/null || true)"
      current="$(readlink -f "/run/current-system/$part" 2>/dev/null || true)"
      [ -n "$booted" ] && [ "$booted" != "$current" ] && reboot=true
    done
    version="$(cat /run/current-system/nixos-version 2>/dev/null || true)"
    if [[ "$version" =~ \.([0-9]{8})\. ]]; then pkgdate="''${BASH_REMATCH[1]}"; fi
    gen_link="$(readlink /nix/var/nix/profiles/system 2>/dev/null || true)"
    gen_time="$(stat -c %Y /nix/var/nix/profiles/system 2>/dev/null || true)"
    sudo_rules="$(sudo -n -l 2>/dev/null | sed -n 's/.*NOPASSWD: //p' | tr ',' '\n' | sed 's/^ *//; s/ *$//' | grep -v '^$' || true)"
    accounts="$(getent passwd 2>/dev/null | awk -F: '$3 >= 1000 && $3 < 60000 && $7 !~ /(nologin|false)$/ { print $1 }' || true)"
    if [ "$(shield_cfg '.clamav')" = true ]; then
      clam_db="$(stat -c %Y /var/lib/clamav/daily.cld /var/lib/clamav/daily.cvd 2>/dev/null | sort -n | tail -n 1 || true)"
      if journal_readable; then
        found="$(journalctl -q --no-pager -o cat --since "-7d" -u clamav-daemon.service 2>/dev/null | grep -c 'FOUND' || true)"
      fi
    fi
    jq -n -c --arg encrypted "$encrypted" --arg sb "$sb" --argjson reboot "$reboot" \
      --arg version "$version" --arg pkgdate "$pkgdate" --arg gen "$gen_link" --arg genTime "$gen_time" \
      --arg kernel "$(uname -r)" --arg sudo "$sudo_rules" --arg accounts "$accounts" \
      --arg clam "$(if [ "$(shield_cfg '.clamav')" = true ]; then unit_state system clamav-daemon.service; else printf off; fi)" \
      --arg clamDb "$clam_db" --arg found "$found" \
      --arg failed "$(systemctl --failed --plain --no-legend 2>/dev/null | awk '{print $1}' | grep -v '^$' || true)" '
      def lines: split("\n") | map(select(. != ""));
      { diskEncrypted: (if $encrypted == "true" then true elif $encrypted == "false" then false else null end),
        secureBoot: $sb,
        rebootNeeded: $reboot,
        version: $version,
        packagesDate: (if $pkgdate == "" then null else ($pkgdate | strptime("%Y%m%d") | mktime) end),
        generation: ($gen | capture("system-(?<n>[0-9]+)-link").n // null),
        generationTime: ($genTime | tonumber? // null),
        kernel: $kernel,
        passwordlessSudo: ($sudo | lines),
        accounts: ($accounts | lines),
        antivirus: { state: $clam, databaseTime: ($clamDb | tonumber? // null), found7d: ($found | tonumber? // null) },
        failedUnits: ($failed | lines) }'
  }

  # `matrix security shield system [--json]`
  cmd_shield_system() {
    shield_options system "$@" || return 1
    local facts
    facts="$(shield_system_json)"
    if [ "$SHIELD_JSON_OUT" -eq 1 ]; then jq . <<< "$facts"; return 0; fi
    f() { jq -r "$1" <<< "$facts"; }
    local now age
    now="$(date +%s)"
    table_begin "system: $CURRENT_HOST"
    table_columns "" what detail
    table_empty "nothing to report"
    case "$(f .diskEncrypted)" in
      true) table_row "$(cell success "●")" "disk" "encrypted (the root file system is on LUKS)" ;;
      false) table_row "$(cell warning "◐")" "disk" "$(cell warning "not encrypted: whoever has the disk can read it")" ;;
      *) table_row "$(cell muted "·")" "disk" "$(cell muted "could not tell")" ;;
    esac
    case "$(f .secureBoot)" in
      on) table_row "$(cell success "●")" "secure boot" "on" ;;
      off) table_row "$(cell warning "◐")" "secure boot" "$(cell warning "off: any boot loader would start")" ;;
      *) table_row "$(cell muted "·")" "secure boot" "$(cell muted "$(f .secureBoot)")" ;;
    esac
    if [ "$(f '.packagesDate // 0')" != 0 ]; then
      age=$(( (now - $(f '.packagesDate')) / 86400 ))
      if [ "$age" -gt 60 ]; then
        table_row "$(cell warning "◐")" "packages" "$(cell warning "$age days old ($(f .version)): update the flake")"
      else
        table_row "$(cell success "●")" "packages" "$age days old ($(f .version))"
      fi
    fi
    if [ "$(f .rebootNeeded)" = true ]; then
      table_row "$(cell warning "◐")" "reboot" "$(cell warning "the new kernel runs only after a reboot (running $(f .kernel))")"
    else
      table_row "$(cell success "●")" "reboot" "none needed (kernel $(f .kernel))"
    fi
    table_row "$(cell dim "·")" "generation" "$(f '.generation // "?"'), built $(relative_time "@$(f '.generationTime // 0')")"
    if [ "$(f '.passwordlessSudo | length')" -gt 0 ]; then
      table_row "$(cell accent "●")" "root, no password" "$(f '.passwordlessSudo | map(split("/") | last) | join(", ")')"
    else
      table_row "$(cell success "●")" "root, no password" "nothing"
    fi
    table_row "$(cell dim "·")" "accounts" "$(f '.accounts | join(", ")')"
    case "$(f .antivirus.state)" in
      off) table_row "$(cell muted "·")" "antivirus" "$(cell muted "none")" ;;
      active) table_row "$(cell success "●")" "antivirus" "clamav running, database $(relative_time "@$(f '.antivirus.databaseTime // 0')"), $(f '.antivirus.found7d // "?"') found in 7 days" ;;
      *) table_row "$(cell error "○")" "antivirus" "$(cell error "clamav $(f .antivirus.state)")" ;;
    esac
    if [ "$(f '.failedUnits | length')" -gt 0 ]; then
      table_row "$(cell error "○")" "failed services" "$(cell error "$(f '.failedUnits | join(", ")')")"
    else
      table_row "$(cell success "●")" "failed services" "none"
    fi
    table_end
  }

  # --- packages -------------------------------------------------------------

  # The running system's packages with a known security problem that no update
  # fixes yet, worst first, as the last security update left them
  # (matrix/system/matrix/security-check.py):
  #
  #   { checked, current, run: { ok, at, why }, updated: [{ name, previous, version, at }],
  #     packages: [{ name, version, score, held, since, problems: [{ cve, score, text }] }] }
  #
  #   checked   when, or null before the first check
  #   current   false when the system was switched since
  #   run       how the last security update ended. One that fails installs
  #             nothing, so fixes that are out stay out
  #   held      a fix was found in a candidate but has not been installed
  packages_json() {
    local saved=/dev/null system log="" f at=0 ok=true why=""
    # Even one system's advisories can exceed the size of a command argument.
    # Let jq read the file directly. Before the first scan there is no file.
    if [ -e "$SECURITY_OPEN_FILE" ]; then saved="$SECURITY_OPEN_FILE"; fi
    system="$(readlink -f /run/current-system 2>/dev/null || true)"
    for f in "$HOME/.local/state/matrix/builds"/security-*.log; do
      [ -r "$f.status" ] && log="$f"
    done
    if [ -n "$log" ]; then
      at="$(stat -c %Y "$log" 2>/dev/null || echo 0)"
      case "$(cat "$log.status" 2>/dev/null || true)" in
        0 | 130) ;; # 130: stopped by hand
        *)
          ok=false
          why="$(grep -vE '^(matrix security-update .* finished \(exit [0-9]+\)|[[:space:]]*)$' "$log" | tail -n 1 | tr -d '\000-\037' || true)" ;;
      esac
    fi
    jq -n -c --slurpfile saved "$saved" --arg system "$system" --argjson at "$at" --argjson ok "$ok" --arg why "''${why:0:500}" '
      ($saved[0].systems // {}) as $systems
      | ($systems[$system] // ([$systems[]] | max_by(.checked))) as $entry
      | {
          checked: ($entry.checked // null),
          current: ($systems | has($system)),
          updated: ($saved[0].updated // []),
          run: (if $at == 0 then null else { ok: $ok, at: $at, why: $why } end),
          packages: ([$entry.problems[]?]
            # One update can fix only some reports for the same package.
            | group_by([.name, .version, (.held // false)])
            | map({
                name: .[0].name, version: .[0].version,
                score: (map(.score // 0) | max), held: (.[0].held // false), since: (map(.since) | min),
                problems: (sort_by([-(.score // 0), .cve]) | map({ cve, score, text }))
              })
            | sort_by([-.score, .name, .version]))
        }'
  }

  # `matrix security shield packages [--json]`
  cmd_shield_packages() {
    shield_options packages "$@" || return 1
    local facts checked name version score problems since held role
    if [ "$SHIELD_JSON_OUT" -eq 1 ]; then packages_json | jq .; return; fi
    facts="$(packages_json)"

    checked="$(jq -r '.checked // 0' <<< "$facts")"
    table_begin "no fix yet on $CURRENT_HOST"
    table_columns package version severity problems known fix
    table_align l l r l l l
    if [ "$checked" = 0 ]; then
      table_empty "not checked yet (matrix security-update looks every hour)" muted
    else
      table_empty "no known problem" success
    fi
    while IFS="$US" read -r name version score problems since held; do
      [ -n "$name" ] || continue
      role=muted
      case "$score" in
        10* | [789]*) role=error ;;
        [456]*) role=warning ;;
        0) score="?" ;;
      esac
      table_row "$name" "$version" "$(cell "$role" "$score")" "$problems" "$(relative_time "@$since")" \
        "$(if [ "$held" = true ]; then cell warning "held back"; else cell muted "none yet"; fi)"
    done < <(jq -r '.packages[] | [.name, .version, (.score | tostring),
        ([.problems[:3][].cve] | join(", ")) + (if (.problems | length) > 3 then " +\((.problems | length) - 3)" else "" end),
        (.since | tostring), (.held | tostring)] | join("\u001f")' <<< "$facts")
    table_end

    if [ "$(jq -r '.run != null and (.run.ok | not)' <<< "$facts")" = true ]; then
      printf '%s\n' "$(cell warning "the last security update failed: $(jq -r '.run.why' <<< "$facts")")"
    fi
    [ "$checked" = 0 ] || note "checked $(relative_time "@$checked"); a fix is installed by itself once Nixpkgs has it"
    return 0
  }

  # --- general --------------------------------------------------------------

  # Is a unit running? "active", "inactive", "failed"… or "missing".
  unit_state() {
    local scope="$1" unit="$2" state
    if [ "$scope" = user ]; then
      state="$(systemctl --user is-active "$unit" 2>/dev/null || true)"
    else
      state="$(systemctl is-active "$unit" 2>/dev/null || true)"
    fi
    printf '%s' "''${state:-missing}"
  }

  # Everything `general` reports, as one JSON object: the table below is drawn
  # from it, and --json is it.
  shield_facts() {
    local fw_unit_state ports logins vpn tor tail watchers ssh_state since

    fw_unit_state="$(unit_state system "$(shield_cfg '.firewall.unit')")"
    ports="$(shield_ports_json)"

    since=$(( $(date +%s) - 86400 ))
    logins="$(ssh_attempts_json "$since")"

    vpn='null'
    if [ -n "$VPN_CLI" ]; then
      vpn="$("$VPN_CLI" status --json 2>/dev/null || true)"
      jq -e 'type == "object"' <<< "$vpn" >/dev/null 2>&1 || vpn='{"state":"unknown","mode":"unknown"}'
    fi

    tor='null'
    if [ -n "$TOR_CLI" ]; then
      tor="$("$TOR_CLI" status --json 2>/dev/null || true)"
      jq -e 'type == "object"' <<< "$tor" >/dev/null 2>&1 || tor='{"state":"unknown","mode":"unknown"}'
    fi

    tail='null'
    if [ -n "$TAILSCALE_BIN" ]; then
      tail="$(timeout 5 "$TAILSCALE_BIN" status --json 2>/dev/null || true)"
      if jq -e 'type == "object"' <<< "$tail" >/dev/null 2>&1; then
        tail="$(jq -c '{
          state: .BackendState,
          ip: (.Self.TailscaleIPs[0] // ""),
          name: (.Self.HostName // ""),
          exitNode: (if .ExitNodeStatus then
                       ([.Peer[]? | select(.ExitNode) | .HostName] | first // (.ExitNodeStatus.TailscaleIPs[0] // "yes"))
                     else "" end)
        }' <<< "$tail")"
      else
        tail='{"state":"not answering"}'
      fi
    fi

    watchers="$(shield_cfg '.watchers[]' | while read -r unit; do
        printf '{"unit":"%s","state":"%s"}\n' "$unit" "$(unit_state system "$unit.service")"
      done | jq -s -c '.')"

    ssh_state="missing"
    [ "$(shield_cfg '.ssh.enable')" = true ] && ssh_state="$(unit_state system sshd.service)"

    jq -n -c \
      --slurpfile cfg "$SHIELD_JSON" \
      --arg fwState "$fw_unit_state" \
      --argjson ports "$ports" \
      --argjson logins "$logins" \
      --argjson vpn "$vpn" \
      --argjson tor "$tor" \
      --argjson tailscale "$tail" \
      --argjson watchers "$watchers" \
      --arg sshState "$ssh_state" \
      --arg host "$CURRENT_HOST" \
      --arg auditd "$(if [ "$(shield_cfg '.auditd')" = true ]; then unit_state system auditd.service; else printf off; fi)" \
      --arg fctWatch "$(if [ "$(shield_cfg '.fctWatch')" = true ]; then unit_state system matrix-fct-watch.service; else printf off; fi)" \
      --arg clamav "$(if [ "$(shield_cfg '.clamav')" = true ]; then unit_state system clamav-daemon.service; else printf off; fi)" \
      '$cfg[0] as $c | {
        host: $host,
        firewall: {
          enabled: $c.firewall.enable, unit: $c.firewall.unit, state: $fwState,
          allowedTCP: ($c.firewall.allowedTCPPorts + ($c.firewall.allowedTCPPortRanges | map("\(.from)-\(.to)"))),
          allowedUDP: ($c.firewall.allowedUDPPorts + ($c.firewall.allowedUDPPortRanges | map("\(.from)-\(.to)"))),
          trusted: $c.firewall.trustedInterfaces
        },
        ports: {
          listening: ([$ports[] | select(.client | not)] | length),
          open: ([$ports[] | select(.open) | "\(.proto) \(.port)"] | unique)
        },
        ssh: { enabled: $c.ssh.enable, state: $sshState, ports: $c.ssh.ports,
               passwordLogin: ($c.ssh.passwordLogin != false), rootLogin: ($c.ssh.rootLogin // "prohibit-password") },
        logins24h: (if $logins == null then null else {
          outsideSources: ([$logins[] | select(.class == "outside")] | length),
          outsideFailed: ([$logins[] | select(.class == "outside") | .failed + .invalid] | add // 0),
          failed: ([$logins[] | .failed + .invalid] | add // 0),
          accepted: ([$logins[] | .accepted] | add // 0)
        } end),
        vpn: $vpn,
        tor: $tor,
        tailscale: $tailscale,
        watchers: $watchers,
        fileWatch: { auditd: $auditd, fctWatch: $fctWatch },
        antivirus: $clamav,
        docker: { enabled: $c.docker, published: [$ports[] | select(.open and (.verdict | startswith("open: published by Docker"))) | "\(.proto) \(.port)"] }
      }'
  }

  # `matrix security shield general [--json]` — the summary, one row per
  # thing that decides how exposed this host is.
  cmd_shield_general() {
    shield_options general "$@" || return 1
    local facts
    facts="$(shield_facts)"
    if [ "$SHIELD_JSON_OUT" -eq 1 ]; then
      jq '.' <<< "$facts"
      return 0
    fi

    local v
    fact() { jq -r "$1" <<< "$facts"; }

    table_begin "shield: $CURRENT_HOST"
    table_columns "" what detail
    table_empty "nothing to report"

    # The firewall — NixOS's own, this machine's ufw.
    local allowed trusted
    allowed="$(fact '[(if (.firewall.allowedTCP | length) > 0 then "tcp " + (.firewall.allowedTCP | map(tostring) | join(" ")) else empty end),
                   (if (.firewall.allowedUDP | length) > 0 then "udp " + (.firewall.allowedUDP | map(tostring) | join(" ")) else empty end)]
                  | if length == 0 then "nothing" else join("; ") end')"
    trusted="$(fact '.firewall.trusted | join(", ")')"
    if [ "$(fact '.firewall.enabled')" = true ]; then
      if [ "$(fact '.firewall.state')" = active ]; then
        table_row "$(cell success "●")" "firewall" "on; lets in $allowed''${trusted:+; trusts $trusted}"
      else
        table_row "$(cell error "○")" "firewall" "$(cell error "declared on, but $(fact '.firewall.unit') is $(fact '.firewall.state')")"
      fi
    else
      table_row "$(cell warning "◐")" "firewall" "$(cell warning "off: every port listening on all interfaces is open to every network")"
    fi

    # Ports reachable from outside this machine and its tailnet.
    local listening open
    listening="$(fact '.ports.listening')"
    open="$(fact '.ports.open | join(", ")')"
    if [ -n "$open" ]; then
      table_row "$(cell warning "◐")" "open ports" "$listening listening; open from outside: $open"
    else
      table_row "$(cell success "●")" "open ports" "$listening listening; none open from outside"
    fi

    # The SSH server.
    if [ "$(fact '.ssh.enabled')" = true ]; then
      v="port $(fact '.ssh.ports | map(tostring) | join(", ")')"
      if [ "$(fact '.ssh.passwordLogin')" = true ]; then v="$v; $(cell warning "password login on")"; else v="$v; keys only"; fi
      v="$v; root login $(fact '.ssh.rootLogin')"
      if [ "$(fact '.ssh.state')" = active ]; then
        table_row "$(cell success "●")" "ssh server" "running, $v"
      else
        table_row "$(cell error "○")" "ssh server" "$(cell error "$(fact '.ssh.state')"), $v"
      fi
    else
      table_row "$(cell muted "·")" "ssh server" "$(cell muted "not set up on this host")"
    fi

    # Who tried to get in during the last day.
    if [ "$(fact '.logins24h')" = null ]; then
      table_row "$(cell muted "·")" "ssh logins (24h)" "$(cell muted "cannot read sshd's records as $(id -un)")"
    elif [ "$(fact '.logins24h.outsideFailed')" -gt 0 ]; then
      table_row "$(cell error "○")" "ssh logins (24h)" \
        "$(cell error "$(fact '.logins24h.outsideFailed') failed from $(fact '.logins24h.outsideSources') outside address(es)") — matrix security shield login"
    else
      table_row "$(cell success "●")" "ssh logins (24h)" \
        "$(fact '.logins24h.accepted') accepted, $(fact '.logins24h.failed') failed; none failed from outside"
    fi

    # The VPN.
    case "$(fact '.vpn.state // "none"')" in
      none) table_row "$(cell muted "·")" "vpn" "$(cell muted "not set up on this host")" ;;
      on) table_row "$(cell success "●")" "vpn" "$(fact '.vpn.name'): $(fact '.vpn.chain')" ;;
      connecting) table_row "$(cell warning "◐")" "vpn" "$(cell warning "$(fact '.vpn.name'): connecting")" ;;
      blocked) table_row "$(cell warning "◐")" "vpn" "disconnected, direct Wi-Fi blocked" ;;
      missing) table_row "$(cell error "○")" "vpn" "missing Proton profile, direct Wi-Fi blocked" ;;
      off) table_row "$(cell muted "○")" "vpn" "none up" ;;
      *) table_row "$(cell warning "◐")" "vpn" "$(cell warning "status unknown")" ;;
    esac

    # Tor.
    case "$(fact '.tor.state // "none"')" in
      none) table_row "$(cell muted "·")" "tor" "$(cell muted "not set up on this host")" ;;
      on) table_row "$(cell success "●")" "tor" "$(fact '.tor.chain')" ;;
      starting) table_row "$(cell warning "◐")" "tor" "$(cell warning "starting ($(fact '.tor.bootstrap // 0')%)")" ;;
      off) table_row "$(cell muted "○")" "tor" "off (order $(fact '.tor.order'))" ;;
      *) table_row "$(cell error "○")" "tor" "$(cell error "$(fact '.tor.state'): nothing gets out (matrix security shield tor status)")" ;;
    esac

    # The tailnet.
    case "$(fact '.tailscale.state // "none"')" in
      none) table_row "$(cell muted "·")" "tailscale" "$(cell muted "not set up on this host")" ;;
      Running)
        v="up as $(fact '.tailscale.ip')"
        if [ -n "$(fact '.tailscale.exitNode')" ]; then v="$v; traffic leaves through exit node $(fact '.tailscale.exitNode')"; else v="$v; no exit node"; fi
        table_row "$(cell success "●")" "tailscale" "$v" ;;
      *) table_row "$(cell error "○")" "tailscale" "$(cell error "$(fact '.tailscale.state')")" ;;
    esac

    # security-manager's own watchers.
    local bad
    bad="$(fact '[.watchers[] | select(.state != "active") | "\(.unit | sub("^matrix-security-manager-"; "") | sub("-watch$"; "")) \(.state)"] | join(", ")')"
    if [ -z "$(fact '.watchers[0].unit // ""')" ]; then
      table_row "$(cell muted "·")" "watchers" "$(cell muted "none switched on")"
    elif [ -z "$bad" ]; then
      table_row "$(cell success "●")" "watchers" "$(fact '[.watchers[].unit | sub("^matrix-security-manager-"; "") | sub("-watch$"; "")] | join(", ")') running"
    else
      table_row "$(cell error "○")" "watchers" "$(cell error "not running: $bad")"
    fi

    # Who changes what on disk.
    local auditd fctw
    auditd="$(fact '.fileWatch.auditd')"
    fctw="$(fact '.fileWatch.fctWatch')"
    if [ "$auditd" = off ] && [ "$fctw" = off ]; then
      table_row "$(cell muted "·")" "file watching" "$(cell muted "off (fct-watch is not switched on)")"
    elif { [ "$auditd" = off ] || [ "$auditd" = active ]; } && { [ "$fctw" = off ] || [ "$fctw" = active ]; }; then
      table_row "$(cell success "●")" "file watching" "auditd $auditd, fct-watch $fctw"
    else
      table_row "$(cell error "○")" "file watching" "$(cell error "auditd $auditd, fct-watch $fctw")"
    fi

    # Antivirus, where there is one.
    case "$(fact '.antivirus')" in
      off) table_row "$(cell muted "·")" "antivirus" "$(cell muted "not set up on this host")" ;;
      active) table_row "$(cell success "●")" "antivirus" "clamav running" ;;
      *) table_row "$(cell error "○")" "antivirus" "$(cell error "clamav $(fact '.antivirus')")" ;;
    esac

    # Docker publishes ports past the firewall; worth its own line.
    if [ "$(fact '.docker.enabled')" = true ]; then
      v="$(fact '.docker.published | join(", ")')"
      if [ -n "$v" ]; then
        table_row "$(cell warning "◐")" "docker" "$(cell warning "publishes $v past the firewall")"
      else
        table_row "$(cell success "●")" "docker" "publishes nothing to the outside"
      fi
    fi

    table_end
    note "more: matrix security shield port | login | knock | sessions | sudo | system | packages | vpn | tor"
  }

  # ====================================================================
  # compare — every machine side by side
  # ====================================================================

  # How the comparison connects. BatchMode, because a password prompt in the
  # middle of a table helps nobody; accept-new, so a reinstalled host does not
  # need a manual ssh first. The same options `matrix status` uses.
  COMPARE_SSH_OPTS=(-o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new)

  # One machine, as { host, reach, facts }. reach says how it answered:
  #
  #   here         this machine, measured right here
  #   ssh          another NixOS host, which measured itself
  #   off          answered SSH, but has no security-manager (or an old one)
  #   unreachable  did not answer SSH
  #   phone        a device that is not a NixOS host: only SSH is checked
  #   phone-down   the same, not answering
  #
  # Each NixOS host runs its own `shield general --json`, so every column is
  # that machine judged against its own build, never this one guessing.
  compare_one() {
    local host="$1" ip="$2" port="$3" user="$4" nixos="$5" out reach status
    if [ "$host" = "$CURRENT_HOST" ]; then
      jq -n -c --arg h "$host" --argjson f "$(shield_facts)" '{ host: $h, reach: "here", facts: $f }'
      return 0
    fi

    if [ "$nixos" != 1 ]; then
      reach=phone-down
      ssh "''${COMPARE_SSH_OPTS[@]}" -p "$port" "$user@$ip" true >/dev/null 2>&1 && reach=phone
      jq -n -c --arg h "$host" --arg r "$reach" '{ host: $h, reach: $r, facts: null }'
      return 0
    fi

    # The full path: a command over SSH does not always get the login PATH.
    if out="$(ssh "''${COMPARE_SSH_OPTS[@]}" -p "$port" "$user@$ip" \
          /run/current-system/sw/bin/matrix security shield general --json 2>/dev/null)"; then
      status=0
    else
      status=$?
    fi
    if jq -e 'type == "object"' <<< "$out" >/dev/null 2>&1; then
      jq -n -c --arg h "$host" --argjson f "$out" '{ host: $h, reach: "ssh", facts: $f }'
    elif [ "$status" -eq 255 ]; then
      # 255 is ssh's own failure: the host did not answer.
      jq -n -c --arg h "$host" '{ host: $h, reach: "unreachable", facts: null }'
    else
      jq -n -c --arg h "$host" '{ host: $h, reach: "off", facts: null }'
    fi
  }

  # Every machine with a secrets entry, as one JSON array: this host first,
  # then the others in the order they are declared. Asked all at once, so the
  # wait is the slowest machine rather than the sum of them.
  compare_json() {
    local dir host ip port user nixos i=0
    dir="$(mktemp -d)"
    while IFS=$'\t' read -r host ip port user; do
      [ -n "$host" ] || continue
      nixos=0
      jq -e --arg h "$host" 'any(.[]; .hostName == $h)' "$HOSTS_JSON" >/dev/null 2>&1 && nixos=1
      i=$((i + 1))
      compare_one "$host" "$ip" "$port" "$user" "$nixos" > "$dir/$(printf '%03d' "$i")" 2>/dev/null &
    done < <(jq -r '.[] | [.hostName, .ssh.ip, (.ssh.port | tostring), .userName] | @tsv' "$DEVICES_JSON" 2>/dev/null || true)
    wait
    cat "$dir"/* 2>/dev/null | jq -s -c --arg here "$CURRENT_HOST" 'sort_by(.host != $here)'
    rm -rf "$dir"
  }

  # `matrix security compare [--json]` — the shield of every machine, one
  # column each, so a difference between them stands out.
  cmd_compare() {
    local json=0 arg machines
    for arg in "$@"; do
      case "$arg" in
        --json) json=1 ;;
        *) fail "unknown argument for compare: $arg"; return 1 ;;
      esac
    done

    machines="$(compare_json)"
    if [ "$json" -eq 1 ]; then
      jq '.' <<< "$machines"
      return 0
    fi

    local -a hosts=() row=() cells=()
    local i
    mapfile -t hosts < <(jq -r '.[].host' <<< "$machines")
    table_begin "shield: every machine"
    table_columns "" "''${hosts[@]}"
    table_empty "no machines declared" muted

    # One line per row: the label, then a role and a text for each machine,
    # joined on US. What each cell says is the short form of what `shield
    # general` says about that one machine.
    while IFS="$US" read -r -a row; do
      [ "''${#row[@]}" -gt 0 ] || continue
      cells=("''${row[0]}")
      for ((i = 1; i < ''${#row[@]}; i += 2)); do
        cells+=("$(cell "''${row[$i]}" "''${row[$((i + 1))]:-}")")
      done
      table_row "''${cells[@]}"
    done < <(jq -r '
      def shorten($n): if length > $n then .[:$n] + ["+\(length - $n)"] else . end;
      def reached:
        { here: ["success", "● this machine"], ssh: ["success", "● over ssh"],
          off: ["warning", "◐ no security-manager"], unreachable: ["error", "○ unreachable"],
          phone: ["accent", "● phone, ssh only"], "phone-down": ["error", "○ phone, unreachable"] }[.reach]
        // ["muted", .reach];
      def firewall:
        if .firewall.enabled | not then ["warning", "◐ off"]
        elif .firewall.state == "active" then ["success", "● on"]
        else ["error", "○ \(.firewall.state)"] end;
      def ports:
        if (.ports.open | length) == 0 then ["success", "● none open (\(.ports.listening) listening)"]
        else ["warning", "◐ open: " + (.ports.open | shorten(3) | join(", "))] end;
      def sshd:
        if .ssh.enabled | not then ["muted", "· not set up"]
        elif .ssh.state != "active" then ["error", "○ \(.ssh.state)"]
        elif .ssh.passwordLogin then ["warning", "◐ passwords on, port \(.ssh.ports | map(tostring) | join(","))"]
        else ["success", "● keys only, port \(.ssh.ports | map(tostring) | join(","))"] end;
      def logins:
        if .logins24h == null then ["muted", "· cannot read"]
        elif .logins24h.outsideFailed > 0 then ["error", "○ \(.logins24h.outsideFailed) failed from outside"]
        else ["success", "● \(.logins24h.accepted) in, \(.logins24h.failed) failed"] end;
      def vpn:
        ((.vpn // {}).state // "none") as $m
        | { none: ["muted", "· none"], on: ["success", "● \(.vpn.name)"], connecting: ["warning", "◐ connecting"],
            blocked: ["warning", "◐ Wi-Fi blocked"], missing: ["error", "○ missing profile"],
            off: ["muted", "○ off"] }[$m] // ["warning", "◐ unknown"];
      def tor:
        ((.tor // {}).state // "none") as $m
        | { none: ["muted", "· none"], on: ["success", "● on, \(.tor.order)"], starting: ["warning", "◐ starting"],
            off: ["muted", "○ off"] }[$m] // ["error", "○ \($m)"];
      def tailnet:
        ((.tailscale // {}).state // "none") as $s
        | if $s == "none" then ["muted", "· none"]
          elif $s == "Running" then ["success", "● \(.tailscale.ip)"
                                     + (if (.tailscale.exitNode // "") != "" then " via \(.tailscale.exitNode)" else "" end)]
          else ["error", "○ \($s)"] end;
      def watchers:
        [.watchers[] | select(.state != "active") | "\(.unit | sub("^matrix-security-manager-"; "") | sub("-watch$"; "")) \(.state)"] as $bad
        | if (.watchers | length) == 0 then ["muted", "· none"]
          elif ($bad | length) == 0 then ["success", "● \(.watchers | length) running"]
          else ["error", "○ " + ($bad | join(", "))] end;
      def files:
        .fileWatch as $w
        | if $w.auditd == "off" and $w.fctWatch == "off" then ["muted", "· off"]
          elif ($w.auditd == "off" or $w.auditd == "active") and ($w.fctWatch == "off" or $w.fctWatch == "active")
          then ["success", "● " + ([(if $w.auditd == "active" then "auditd" else empty end),
                                    (if $w.fctWatch == "active" then "fct-watch" else empty end)] | join(", "))]
          else ["error", "○ auditd \($w.auditd), fct-watch \($w.fctWatch)"] end;
      def antivirus:
        if .antivirus == "off" then ["muted", "· none"]
        elif .antivirus == "active" then ["success", "● clamav"]
        else ["error", "○ clamav \(.antivirus)"] end;
      def docker:
        if .docker.enabled | not then ["muted", "· none"]
        elif (.docker.published | length) == 0 then ["success", "● publishes nothing"]
        else ["warning", "◐ publishes " + (.docker.published | shorten(3) | join(", "))] end;
      # A machine that could not be asked has nothing to say past "reached".
      def fact(f): if .facts == null then ["muted", "·"] else (.facts | f) end;
      def row($label; f): [$label] + (map(f) | add // []) | join("\u001f");
      row("reached"; reached),
      row("firewall"; fact(firewall)),
      row("open ports"; fact(ports)),
      row("ssh server"; fact(sshd)),
      row("ssh logins (24h)"; fact(logins)),
      row("vpn"; fact(vpn)),
      row("tor"; fact(tor)),
      row("tailscale"; fact(tailnet)),
      row("watchers"; fact(watchers)),
      row("file watching"; fact(files)),
      row("antivirus"; fact(antivirus)),
      row("docker"; fact(docker))' <<< "$machines")

    table_end
    note "one machine in full: matrix security shield general, run on that machine"
  }

  # ====================================================================
  # dispatch
  # ====================================================================

  # `shield vpn` and `shield tor` belong to their own commands: everything
  # after them, -h included, goes there, and they draw their own screens.
  if [ "''${1:-}" = shield ] && { [ "''${2:-}" = vpn ] || [ "''${2:-}" = tor ]; }; then
    what="$2"
    shift 2
    cli="$VPN_CLI"; module=matrix/system/openvpn
    [ "$what" = tor ] && { cli="$TOR_CLI"; module=matrix/system/tor; }
    if [ -z "$cli" ]; then
      if [ $# -eq 0 ] || help_wanted "$@"; then
        help_output shield "$what"
        exit 0
      fi
      fail "$what is not set up on $CURRENT_HOST (the host does not import $module)"
      exit 1
    fi
    exec "$cli" "$@"
  fi

  # -h after any command answers with that command's screen.
  if help_wanted "$@"; then
    help_output "$@"
    exit 0
  fi

  case "''${1:-}" in
    # On its own: every machine side by side, which is the question most
    # often asked of it. Every command is one -h away.
    "")
      cmd_compare
      note "every command: matrix security -h"
      ;;

    compare) shift; cmd_compare "$@" ;;

    network)
      shift
      case "''${1:-}" in
        "") help_output network ;;
        list) shift; cmd_network_list "$@" ;;
        rename) shift; cmd_network_rename "$@" ;;
        wifi) shift; cmd_network_wifi "$@" ;;
        trust) shift; cmd_network_trust true "$@" ;;
        untrust) shift; cmd_network_trust false "$@" ;;
        *) fail "unknown command: network $1"; echo >&2; help_output network >&2; exit 1 ;;
      esac
      ;;

    shield)
      shift
      case "''${1:-}" in
        "") help_output shield ;;
        general) shift; cmd_shield_general "$@" ;;
        port | ports) shift; cmd_shield_port "$@" ;;
        login | logins) shift; cmd_shield_login "$@" ;;
        knock | knocks) shift; cmd_shield_knock "$@" ;;
        sessions) shift; cmd_shield_sessions "$@" ;;
        sudo) shift; cmd_shield_sudo "$@" ;;
        system) shift; cmd_shield_system "$@" ;;
        packages) shift; cmd_shield_packages "$@" ;;
        *) fail "unknown command: shield $1"; echo >&2; help_output shield >&2; exit 1 ;;
      esac
      ;;

    # The older forms, kept because scripts and muscle memory still type
    # them. Strict about their arguments, as they always were.
    list)
      case "''${2:-}" in
        network-device) shift 2; cmd_network_list "$@" ;;
        *) fail "Usage: matrix security network list (or the older: list network-device)"; exit 1 ;;
      esac
      ;;
    config)
      if [ "''${2:-}" = network-device ] && [ "''${3:-}" = rename ] && [ -n "''${4:-}" ] && [ -n "''${5:-}" ]; then
        write_name "$(normalize_mac "$4")" "$5"
      else
        fail "Usage: matrix security network rename <mac> <name> (or the older: config network-device rename <mac> <name>)"
        exit 1
      fi
      ;;

    log)
      # Kept as an explicit signpost rather than silently gone, because muscle
      # memory will type it for a while.
      fail "security-manager log has moved to matrix log"
      printf 'try: matrix log %s\n' "''${2:-<kind>}" >&2
      printf 'run: matrix log --help   for every kind\n' >&2
      exit 1
      ;;

    help) shift; help_output "$@" ;;
    --json) help_output --json ;;
    *)
      fail "unknown command: $1"
      echo >&2
      help_output >&2
      exit 1
      ;;
  esac
''
