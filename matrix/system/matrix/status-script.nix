# status-script — `matrix status`: what is running now on every device, and
# what finished lately (./default.nix puts it after log-script.nix, whose
# readers the history uses). Returns the script text.
{ ... }:

''
  # --- status current -----------------------------------------------------------
  #
  # Two things count as running:
  #
  #   fct operations  the one-file-per-operation state fct's wrappers keep on
  #                   tmpfs ($XDG_RUNTIME_DIR/matrix/fct/*.json) and delete
  #                   when they finish, with progress
  #   matrix units    any matrix-* unit, system or user, that is activating:
  #                   a oneshot mid-run — a sync, a backup, a git-sync — or
  #                   one waiting to retry after a failure
  #
  # Read over SSH per host like every other view: a transfer running on the
  # server is exactly the thing you want to see from the laptop.
  #
  # A wrapper killed with -9 never cleans up after itself, so any fct entry
  # whose recorded pid is gone is pruned by the host that owns it. That is why
  # this needs no timer and no service: the only thing that reads these files
  # is also the thing that tidies them.

  # What one host answers, a line each:
  #   ok                                       it answered at all
  #   fct<TAB><state json>                     a running fct operation
  #   unit<TAB><scope><TAB><unit><TAB><sub><TAB><since><TAB><description>
  #
  # Runs remotely: no single quotes (see run_on_host).
  status_probe_script() {
    cat <<REMOTE_SCRIPT
  printf "ok\n"
  dir="\''${XDG_RUNTIME_DIR:-/tmp}/matrix/fct"
  if [ -d "\$dir" ]; then
    for f in "\$dir"/*.json; do
      [ -e "\$f" ] || continue
      json="\$(cat "\$f" 2>/dev/null)" || continue
      [ -n "\$json" ] || continue
      pid="\$(printf "%s" "\$json" | jq -r ".pid // empty" 2>/dev/null || true)"
      if [ -n "\$pid" ] && ! kill -0 "\$pid" 2>/dev/null; then
        rm -f "\$f"
        continue
      fi
      printf "fct\t%s\n" "\$json"
    done
  fi
  REMOTE_SCRIPT
    # The smoke tests set this: they check fct's state files, and whatever the
    # machine running them happens to have mid-run must not change the answer.
    [ "''${MATRIX_STATUS_SKIP_UNITS:-0}" = 1 ] && return 0
    # The unit's own properties, not list-units' columns: those shift when a
    # unit has a job pending (a JOB column appears), which an activating unit
    # usually has. --timestamp=unix gives "@<seconds>", so there is no date
    # format to parse on the way back.
    cat <<REMOTE_SCRIPT
  for scope in system user; do
    if [ "\$scope" = user ]; then set -- --user; else set --; fi
    systemctl "\$@" list-units "matrix-*" --state=activating --no-legend --plain 2>/dev/null |
      while read -r unit _rest; do
        [ -n "\$unit" ] || continue
        sub=""; description=""; since=""
        while IFS= read -r line; do
          case "\$line" in
            SubState=*) sub="\''${line#SubState=}" ;;
            Description=*) description="\''${line#Description=}" ;;
            InactiveExitTimestamp=*) since="\''${line#InactiveExitTimestamp=}" ;;
          esac
        done < <(systemctl "\$@" show --timestamp=unix -p SubState -p Description -p InactiveExitTimestamp "\$unit" 2>/dev/null)
        printf "unit\t%s\t%s\t%s\t%s\t%s\n" "\$scope" "\$unit" "\$sub" "\''${since#@}" "\$description"
      done
  done
  REMOTE_SCRIPT
  }

  # Every host's answer, and every other device's reachability, as one JSON
  # array — what --json prints and what the table is drawn from.
  status_entries() {
    local dir="$1" host _ip _port _user
    {
      while IFS=$'\t' read -r host _ip _port _user; do
        jq -R -n -c --arg host "$host" '
          [ inputs | split("\t") ] as $rows
          | if ($rows | map(.[0]) | index("ok")) == null then
              { host: $host, type: "host", reachable: false }
            else
              ( $rows[] | select(.[0] == "fct")
                | (.[1:] | join("\t") | try fromjson catch null)
                | select(type == "object")
                | { host: $host, type: "file-operation", command, percent, current_file,
                    source, target, rate, eta, started, pid } ),
              ( $rows[] | select(.[0] == "unit")
                | ((.[4] // "") | try tonumber catch null) as $since
                | { host: $host, type: "unit", scope: .[1], unit: .[2], sub: .[3],
                    state: (if .[3] == "auto-restart" then "retrying" else "running" end),
                    since: $since,
                    seconds: (if $since then ((now - $since) | floor) else null end),
                    description: (.[5] // "") } ),
              { host: $host, type: "host", reachable: true }
            end' < "$dir/host-$host" 2>/dev/null || true
      done < <(hosts_tsv "$HOSTS_JSON")

      while IFS=$'\t' read -r host _ip _port _user; do
        [ -f "$dir/device-$host" ] || continue
        jq -n -c --arg host "$host" --arg status "$(cat "$dir/device-$host")" \
          '{ host: $host, type: "device", reachable: ($status == "connected"), status: $status }'
      done < <(hosts_tsv "$DEVICES_JSON")
    } | jq -s -c '.'
  }

  status_current() {
    local json=0 arg dir host ip port user entries running
    for arg in "$@"; do
      case "$arg" in
        --json) json=1 ;;
        *) fail "unknown option for matrix status current: $arg"; return 1 ;;
      esac
    done

    # Every host at once, so the wait is the slowest host rather than the sum.
    dir="$(mktemp -d)"
    while IFS=$'\t' read -r host ip port user; do
      run_on_host "$host" "$ip" "$port" "$user" "$(status_probe_script)" > "$dir/host-$host" 2>/dev/null &
    done < <(hosts_tsv "$HOSTS_JSON")
    # Devices that are not NixOS hosts (the phone) have nothing of ours
    # running on them; whether they answer is all there is to say.
    while IFS=$'\t' read -r host ip port user; do
      is_nixos_host "$host" && continue
      probe_device "$ip" "$port" "$user" > "$dir/device-$host" 2>/dev/null &
    done < <(hosts_tsv "$DEVICES_JSON")
    wait

    entries="$(status_entries "$dir")"
    rm -rf "$dir"

    if [ "$json" = 1 ]; then
      printf '%s\n' "$entries"
      return 0
    fi

    running="$(jq '[.[] | select(.type == "file-operation" or .type == "unit")] | length' <<< "$entries")"
    if [ "$running" -eq 0 ]; then
      note "nothing is running on any host right now — nothing is being copied, moved or downloaded"
    else
      status_current_table "$entries"
    fi
    status_hosts_line "$entries"
  }

  # One row per running thing. Units show how long they have been at it,
  # fct operations their progress, rate and eta.
  status_current_table() {
    local entries="$1" type host what pct detail rate time state progress
    local -r detail_max=48

    table_begin "running now"
    table_columns host what progress pct detail rate time
    table_align l l l r l r r

    while IFS="$LOG_US" read -r type host what pct detail rate time state; do
      case "$type" in
        file-operation)
          table_row \
            "$(cell accent "$host")" \
            "$(cell bold "$what")" \
            "$(cell success "$(progress_bar "$pct")")" \
            "$pct%" \
            "$(truncate_tail "$detail" "$detail_max")" \
            "$(cell dim "$rate")" \
            "$(cell dim "$time")"
          ;;
        unit)
          if [ "$state" = retrying ]; then
            progress="$(cell warning "↻ waiting to retry")"
          else
            progress="$(cell warning "◐ running")"
          fi
          table_row \
            "$(cell accent "$host")" \
            "$(cell bold "$what")" \
            "$progress" \
            "" \
            "$(truncate_tail "$detail" "$detail_max")" \
            "" \
            "$(cell dim "$([ -n "$time" ] && human_duration "$time")")"
          ;;
      esac
    done < <(jq -r '
      # A unit name, as what it is doing.
      def unit_what:
        sub("\\.service$"; "")
        | if test("^matrix-sync-backup-manager-sync-") then "sync"
          elif test("^matrix-sync-backup-manager-backup-") then "backup"
          elif test("^matrix-sync-backup-manager-watch-") then "sync watch"
          else sub("^matrix-"; "") end;
      .[] | select(.type == "file-operation" or .type == "unit")
      | if .type == "file-operation" then
          [ "file-operation", .host, (.command // "?"), ((.percent // 0) | tostring),
            (if (.current_file // "") != "" then .current_file else (.target // "") end),
            (.rate // ""), (if (.eta // "") != "" then "eta " + .eta else "" end), "" ]
        else
          [ "unit", .host, (.unit | unit_what),  "",
            # "sync-backup-manager sync: <pair>" -> "<pair>": the what column
            # already says it is a sync.
            ((.description // .unit) | sub("^sync-backup-manager [a-z ]+: "; "")),
            "", ((.seconds // "") | tostring), .state ]
        end
      | map(tostring | gsub("[\u001f\n]"; " ")) | join("\u001f")' <<< "$entries")

    table_end
  }

  # Who answered: every host and device on one line, so "nothing is running"
  # cannot be mistaken for "nothing could be asked".
  status_hosts_line() {
    local entries="$1" line="" host type reachable
    while IFS=$'\t' read -r host type reachable; do
      case "$type:$reachable" in
        host:true) line="$line $(cell accent "$host") $(cell success "answered") ·" ;;
        host:false) line="$line $(cell accent "$host") $(cell error "unreachable") ·" ;;
        device:true) line="$line $(cell accent "$host") $(cell success "reachable") $(cell dim "(not NixOS: nothing to read)") ·" ;;
        device:false) line="$line $(cell accent "$host") $(cell warning "not reachable") ·" ;;
      esac
    done < <(jq -r '.[] | select(.type == "host" or .type == "device") | [.host, .type, (.reachable | tostring)] | @tsv' <<< "$entries")
    [ -n "$line" ] && printf '%shosts:%s%s\n' "$C_DIM" "$C_RESET" "''${line% ·}"
    return 0
  }

  # --- status history -------------------------------------------------------------
  #
  # What finished lately, on every host, newest first: the outcome records
  # (success, warn, fail — not "started") of the kinds below, read with the
  # same readers as `matrix log`. A kind no host keeps is left out quietly, so
  # the list can name things only some machines run.
  #
  # Syncthing's events are left out of the default list: it reports every
  # file it moves, and a minute of it would push every sync and backup run off
  # the screen. `--kind sync` asks for them by name.
  STATUS_HISTORY_KINDS="file sync git-sync build"

  status_history() {
    local json=0 limit=50 cap kind records drop=""
    local -a kinds=() wanted=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --json) json=1 ;;
        --limit) limit="''${2:-}"; shift ;;
        --limit=*) limit="''${1#*=}" ;;
        --kind) wanted+=("''${2:-}"); shift ;;
        --kind=*) wanted+=("''${1#*=}") ;;
        *) fail "unknown option for matrix status history: $1"; return 1 ;;
      esac
      shift
    done

    if [ -z "$limit" ] || [ -n "''${limit//[0-9]/}" ] || [ "$limit" -lt 1 ]; then
      fail "--limit takes a number of actions, like --limit 100"
      return 1
    fi

    if [ "''${#wanted[@]}" -gt 0 ]; then
      for kind in "''${wanted[@]}"; do
        if ! log_kind_valid "$kind"; then
          fail "unknown kind: $kind"
          printf 'known kinds: %s\n' "$LOG_KINDS" >&2
          return 1
        fi
        kinds+=("$kind")
      done
    else
      for kind in $STATUS_HISTORY_KINDS; do
        log_kind_valid "$kind" && kinds+=("$kind")
      done
      drop=syncthing
    fi

    # How far back each source is read. Most records are not outcomes (every
    # run says it started), and one busy source can crowd out the rest, so it
    # reads well past the limit rather than exactly to it.
    cap=$((limit * 20))
    [ "$cap" -lt 500 ] && cap=500

    log_sources "''${kinds[@]}"
    if [ "''${#LOG_S_HOST[@]}" -eq 0 ]; then
      records=""
    else
      records="$({ log_merged_newest json "$cap" 1 | cut -f2- \
        | jq -c --arg drop "$drop" 'select(.service != $drop)' | head -n "$limit"; } 2>/dev/null || true)"
    fi

    if [ "$json" = 1 ]; then
      if [ -n "$records" ]; then jq -s -c '.' <<< "$records"; else printf '[]\n'; fi
      return 0
    fi

    local epoch host what name status detail
    table_begin "history: ''${kinds[*]}"
    table_columns when host what name result detail
    table_empty "nothing finished yet in: ''${kinds[*]}" success
    while IFS="$LOG_US" read -r epoch host what name status detail; do
      table_row \
        "$(cell dim "$(relative_time "@$epoch")")" \
        "$(cell accent "$host")" \
        "$what" \
        "$(cell bold "$(truncate_tail "$name" 32)")" \
        "$(cell "$(log_role_for "$status")" "$status")" \
        "$(truncate_tail "$detail" 60)"
    done < <([ -n "$records" ] && jq -r '
      def what:
        (.service // "") as $s | (.command // "") as $c
        | if $s == "fct" then (if $c != "" then $c else "fct" end)
          elif $s == "fct-watch" then "changed"
          elif $s == "sync-backup-manager" then
            (if $c == "rsync" then "sync" elif $c == "borg" then "backup" else $c end)
          elif $s == "security-manager" or $s == "syncthing" then (if $c != "" then $c else $s end)
          elif $c != "" and $c != $s then $s + " " + $c
          else $s end;
      def named:
        if (.name // "") != "" then .name
        else ((.target // .source // "") | sub("/+$"; "") | split("/") | last // "") end;
      def detail:
        [ (if (.total // "") == "1" then "1 file"
           elif (.total // "") != "" then "\(.total) files" else empty end),
          (if (.size // "") != "" then "\(.size) MB" else empty end),
          ((.log // .data // "") | select(. != "")) ]
        | join(" · ");
      [ (.epoch // "0"), (.host // "?"), what, named, (.status // ""), detail ]
      | map(tostring | gsub("[\u001f\t\r\n]+"; " ")) | join("\u001f")' <<< "$records")
    table_end
  }

  cmd_status() {
    case "''${1:-}" in
      current) shift; status_current "$@" ;;
      history) shift; status_history "$@" ;;
      # A group: its screen says what it holds, instead of guessing which of
      # the two was meant.
      "") help_output status ;;
      *)
        fail "unknown status view: $1"
        printf 'try: matrix status current, or matrix status history\n' >&2
        return 1
        ;;
    esac
  }
''
