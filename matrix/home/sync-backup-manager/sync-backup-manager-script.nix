# The `matrix sync` command: every host's pairs and backups, running one now,
# restoring, and the drives they need. default.nix supplies the lists and the
# drive checks (drive-lib.nix). Returns the script text.
{ ... }:

''
  # Every command answers -h at any depth, and `matrix sync` alone shows what
  # there is to do (see printer-helper-lib's help section).

  # borg must never stop to ask: a repository it has not seen from this
  # machine, or one that moved, would otherwise wait on a question nobody
  # sees when this runs over SSH.
  export BORG_RELOCATED_REPO_ACCESS_IS_OK=yes
  export BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=yes

  # One label per side of a pair: "host:path" when the side is remote, plain
  # "path" when it is local to whichever host runs the pair.
  side_label() {
    jq -r 'if .host then "\(.host):\(.path)" else .path end' <<< "$1"
  }

  move_label() {
    case "$(jq -c '.' <<< "$1")" in
      false | null) echo "no" ;;
      true) echo "immediate" ;;
      *) jq -r '. + " old"' <<< "$1" ;;
    esac
  }

  delete_label() {
    case "$(jq -c '.' <<< "$1")" in
      false | null) echo "no" ;;
      true) echo "yes" ;;
      *) jq -r '"at most \(.)"' <<< "$1" ;;
    esac
  }

  # --- every host's pairs and backups -----------------------------------------
  #
  # SERAPH_REGISTRY is baked from the lists file: every host's pairs and
  # backups, and how to reach each host. This host's own lists are swapped in
  # from SERAPH_PAIRS / SERAPH_BACKUPS, so the tables, the menus and the units
  # all read the same definition.

  REGISTRY_JSON=""

  load_registry() {
    [ -n "$REGISTRY_JSON" ] && return 0
    local pairs='{"pairs":[]}' backups='{"backups":[]}' base='{"hosts":{}}'
    [ -r "$SERAPH_PAIRS" ] && pairs="$(cat "$SERAPH_PAIRS")"
    [ -r "$SERAPH_BACKUPS" ] && backups="$(cat "$SERAPH_BACKUPS")"
    [ -r "$SERAPH_REGISTRY" ] && base="$(cat "$SERAPH_REGISTRY")"
    REGISTRY_JSON="$(jq -c --arg here "$SYNC_HOST" \
      --argjson pairs "$pairs" --argjson backups "$backups" '
      .hosts[$here] = ((.hosts[$here] // { ssh: null })
        + { pairs: ($pairs.pairs // []), backups: ($backups.backups // []) })
    ' <<< "$base")"
  }

  # Every host that has one, this host first: the order tables and menus use.
  registry_hosts() {
    jq -r --arg here "$SYNC_HOST" '
      .hosts | keys | sort_by(if . == $here then "" else . end) | .[]
    ' <<< "$REGISTRY_JSON"
  }

  # "<host>\t<name>" for every pair or backup (kind: pairs | backups).
  registry_names() {
    local host
    for host in $(registry_hosts); do
      jq -r --arg h "$host" --arg kind "$1" \
        '(.hosts[$h][$kind] // [])[] | [$h, .name] | @tsv' <<< "$REGISTRY_JSON"
    done
  }

  # One pair or backup as JSON: registry_entry <kind> <host> <name>
  registry_entry() {
    jq -c --arg kind "$1" --arg h "$2" --arg n "$3" \
      '(.hosts[$h][$kind] // [])[] | select(.name == $n)' <<< "$REGISTRY_JSON"
  }

  # Which host runs a pair or backup. Takes "<name>" or "<host>:<name>" and
  # sets FOUND_HOST and FOUND_NAME. A name two hosts use needs its host.
  FOUND_HOST=""
  FOUND_NAME=""
  find_owner() {
    local kind="$1" want="$2" host="" name="$2" what="''${1%s}"
    local -a found=()
    case "$want" in *:*) host="''${want%%:*}"; name="''${want#*:}" ;; esac
    mapfile -t found < <(registry_names "$kind" \
      | awk -F'\t' -v h="$host" -v n="$name" '$2 == n && (h == "" || $1 == h)')
    case "''${#found[@]}" in
      1)
        FOUND_HOST="''${found[0]%%$'\t'*}"
        FOUND_NAME="''${found[0]#*$'\t'}"
        ;;
      0)
        fail "no $what named $want"
        printf 'known: %s\n' "$(registry_names "$kind" | awk -F'\t' '{ print $1 ":" $2 }' | paste -sd' ' -)" >&2
        return 1
        ;;
      *)
        fail "more than one host has a $what named $name; write it as <host>:$name"
        return 1
        ;;
    esac
  }

  # Pick one pair or backup from a numbered list of every host's. `describe`
  # is a jq expression that turns one entry into the rest of its line.
  pick_entry() {
    local kind="$1" question="$2" describe="$3" host name choice i width=0
    local -a hosts=() names=() details=() lines=()
    while IFS=$'\t' read -r host name; do
      [ -n "$name" ] || continue
      hosts+=("$host")
      names+=("$name")
      details+=("$(registry_entry "$kind" "$host" "$name" | jq -r "$describe")")
      [ "''${#name}" -gt "$width" ] && width="''${#name}"
    done < <(registry_names "$kind")

    if [ "''${#names[@]}" -eq 0 ]; then
      fail "no host has any ''${kind}"
      return 1
    fi
    for i in "''${!names[@]}"; do
      lines+=("$(printf '%-15s %-*s  %s' "''${hosts[$i]}" "$width" "''${names[$i]}" "''${details[$i]}")")
    done
    if ! choice="$(prompt_choice "$question" "''${lines[@]}")"; then
      return 1
    fi
    FOUND_HOST="''${hosts[$((choice - 1))]}"
    FOUND_NAME="''${names[$((choice - 1))]}"
  }

  # What to say when a menu cannot be shown: the argument that replaces it.
  no_menu() {
    prompt_has_tty && return 0
    printf 'pass the name instead: matrix sync %s\n' "$1" >&2
  }

  # Run `matrix sync <args>` on another host over SSH. `tty` gives it this
  # terminal (its menus, questions and Ctrl+C work there); `quiet` is for
  # reading its JSON.
  host_run() {
    local host="$1" mode="$2"; shift 2
    local target port remote
    target="$(jq -r --arg h "$host" '.hosts[$h].ssh // empty | "\(.user)@\(.ip)"' <<< "$REGISTRY_JSON")"
    port="$(jq -r --arg h "$host" '.hosts[$h].ssh.port // 22' <<< "$REGISTRY_JSON")"
    if [ -z "$target" ]; then
      fail "$host has no SSH address (no vault note matrix-host-$host), so nothing can be run there from here"
      return 1
    fi
    local -a opts=(-o ConnectTimeout=10 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -p "$port")
    if [ "$mode" = tty ] && [ -t 0 ] && [ -t 1 ]; then opts+=(-t); fi
    # One string for the far side's shell, every word quoted, so a name with
    # a space in it arrives as one word.
    remote="$(printf '%q ' /run/current-system/sw/bin/matrix sync "$@")"
    [ "$mode" = tty ] && note "on $host:"
    # Expanded here on purpose: $remote is already quoted for the far side.
    # shellcheck disable=SC2029
    ssh "''${opts[@]}" "$target" "$remote"
  }

  # --- tables -----------------------------------------------------------------

  pairs_table() {
    local title="$1" pairs="$2" count i pair
    local -r path_max=40
    count="$(jq 'length' <<< "$pairs")"

    table_begin "$title"
    table_columns name source target every move delete drive
    table_empty "no sync pairs" success

    for ((i = 0; i < count; i++)); do
      pair="$(jq -c ".[$i]" <<< "$pairs")"
      table_row \
        "$(cell bold "$(jq -r '.name' <<< "$pair")")" \
        "$(cell success "$(truncate_tail "$(side_label "$(jq -c '.source' <<< "$pair")")" "$path_max")")" \
        "$(cell accent "$(truncate_tail "$(side_label "$(jq -c '.target' <<< "$pair")")" "$path_max")")" \
        "$(jq -r '.interval' <<< "$pair")" \
        "$(move_label "$(jq -c '.move // false' <<< "$pair")")" \
        "$(delete_label "$(jq -c '.deleteTarget // false' <<< "$pair")")" \
        "$(cell dim "$(jq -r '(.requireMount // "") | if . == "" then "-" else . end' <<< "$pair")")"
    done
    table_end
  }

  # keep { daily: 7, weekly: 4 } -> "7d 4w"
  keep_label() {
    jq -r '(.keep // {}) | to_entries | map("\(.value)\(.key[0:1])") | join(" ")' <<< "$1"
  }

  backups_table() {
    local title="$1" backups="$2" count i backup
    local -r path_max=40
    count="$(jq 'length' <<< "$backups")"

    table_begin "$title"
    table_columns name source repository every keep drive
    table_empty "no backups" success

    for ((i = 0; i < count; i++)); do
      backup="$(jq -c ".[$i]" <<< "$backups")"
      table_row \
        "$(cell bold "$(jq -r '.name' <<< "$backup")")" \
        "$(cell success "$(truncate_tail "$(jq -r '.source' <<< "$backup")" "$path_max")")" \
        "$(cell accent "$(truncate_tail "$(jq -r '.repository' <<< "$backup")" "$path_max")")" \
        "$(jq -r '.interval // "1d"' <<< "$backup")" \
        "$(cell dim "$(keep_label "$backup")")" \
        "$(cell dim "$(jq -r '(.requireMount // "") | if . == "" then "-" else . end' <<< "$backup")")"
    done
    table_end
  }

  # --- config, pairs, backups -------------------------------------------------

  # Every host's pairs and backups, as configured. Static: read from what was
  # built, so it answers with every other machine switched off.
  cmd_config() {
    local json=0 arg host
    for arg in "$@"; do [ "$arg" = --json ] && json=1; done
    load_registry

    if [ "$json" = 1 ]; then
      jq . <<< "$REGISTRY_JSON"
      return 0
    fi

    for host in $(registry_hosts); do
      pairs_table "$host · sync pairs" "$(jq -c --arg h "$host" '.hosts[$h].pairs // []' <<< "$REGISTRY_JSON")"
      echo
      backups_table "$host · backups" "$(jq -c --arg h "$host" '.hosts[$h].backups // []' <<< "$REGISTRY_JSON")"
      echo
    done
  }

  # This host's pairs. A host that does not run sync-backup-manager has no
  # pairs file at all: a normal state, said as such.
  cmd_pairs() {
    if [ ! -f "$SERAPH_PAIRS" ]; then
      table_begin "matrix sync pairs"
      table_empty "sync-backup-manager is not enabled on this host"
      table_end
      return 0
    fi
    if [ "''${1:-}" = --json ]; then
      jq '.pairs' "$SERAPH_PAIRS"
      return 0
    fi
    pairs_table "matrix sync pairs" "$(jq -c '.pairs' "$SERAPH_PAIRS")"
  }

  # --- backups ---------------------------------------------------------------
  #
  # A pair mirrors: the target always looks like the source, and yesterday is
  # gone. A backup keeps history, so these are a separate list with their own
  # commands rather than a flag on a pair.

  backup_field() {
    jq -r --arg n "$1" --arg f "$2" '.backups[] | select(.name == $n) | .[$f] // ""' "$SERAPH_BACKUPS"
  }

  backup_exists() {
    [ -f "$SERAPH_BACKUPS" ] && [ -n "$(backup_field "$1" name)" ]
  }

  require_backup() {
    if [ -z "''${1:-}" ]; then
      fail "which backup? try: matrix sync backups"
      return 1
    fi
    if ! backup_exists "$1"; then
      fail "no backup named $1"
      printf 'known: %s\n' "$(jq -r '[.backups[].name] | join(", ")' "$SERAPH_BACKUPS" 2>/dev/null || true)" >&2
      return 1
    fi
  }

  # The passphrase of an encrypted repository, from its passphraseFile.
  borg_env() {
    local file
    file="$(backup_field "$1" passphraseFile)"
    unset BORG_PASSPHRASE
    if [ -n "$file" ] && [ -r "$file" ]; then
      BORG_PASSPHRASE="$(cat "$file")"
      export BORG_PASSPHRASE
    fi
  }

  # How many archives a backup has and when the newest was made, as JSON —
  # or why that could not be read. --bypass-lock: only a list is read, and a
  # backup that is running holds the lock for as long as it runs.
  archive_summary() {
    local name="$1" repo out rc=0
    repo="$(backup_field "$name" repository)"
    borg_env "$name"
    out="$(timeout 120 borg list --json --bypass-lock "$repo" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ] && jq -e '.archives' <<< "$out" >/dev/null 2>&1; then
      jq -c '{ count: (.archives | length), newest: ((.archives | last | .start) // null) }' <<< "$out"
    else
      [ "$rc" -eq 124 ] && out="no answer within 120 seconds"
      jq -nc --arg e "$(printf '%s' "$out" | grep -v '^$' | tail -n 1)" '{ error: $e }'
    fi
  }

  cmd_backups() {
    local json=0 archives=0 arg name count i all="[]"
    for arg in "$@"; do
      case "$arg" in
        --json) json=1 ;;
        --archives) archives=1 ;;
      esac
    done

    if [ ! -f "$SERAPH_BACKUPS" ]; then
      if [ "$json" = 1 ]; then echo '{"backups":[]}'; return 0; fi
      table_begin "matrix sync backups"
      table_empty "sync-backup-manager is not enabled on this host"
      table_end
      return 0
    fi

    all="$(jq -c '[.backups[] | del(.runners)]' "$SERAPH_BACKUPS")"
    if [ "$archives" = 1 ]; then
      count="$(jq 'length' <<< "$all")"
      for ((i = 0; i < count; i++)); do
        name="$(jq -r ".[$i].name" <<< "$all")"
        all="$(jq -c --argjson i "$i" --argjson a "$(archive_summary "$name")" '.[$i].archives = $a' <<< "$all")"
      done
    fi

    if [ "$json" = 1 ]; then
      jq '{ backups: . }' <<< "$all"
      return 0
    fi

    backups_table "matrix sync backups" "$all"
    if [ "$archives" = 1 ]; then
      echo
      archives_table "$SYNC_HOST" "$(jq -c '{ backups: . }' <<< "$all")"
    fi
  }

  # The archives column of manual-backup's list, for one host's answer.
  archives_text() {
    jq -r '
      if .archives == null then "archives: no answer"
      elif .archives.error then "archives: \(.archives.error)"
      elif (.archives.count // 0) == 0 then "no archives yet"
      else "\(.archives.count) archives, newest \(.archives.newest)" end' <<< "$1"
  }

  archives_table() {
    local host="$1" answer="$2" count i entry newest text
    count="$(jq '.backups | length' <<< "$answer")"
    table_begin "$host · archives"
    table_columns backup archives newest
    table_empty "no backups" success
    for ((i = 0; i < count; i++)); do
      entry="$(jq -c ".backups[$i]" <<< "$answer")"
      newest="$(jq -r '.archives.newest // ""' <<< "$entry")"
      text="$(jq -r 'if .archives.error then "could not read: \(.archives.error)" else "\(.archives.count // 0)" end' <<< "$entry")"
      table_row "$(jq -r '.name' <<< "$entry")" "$text" "$(relative_time "$newest")"
    done
    table_end
  }

  # Archives in one backup's repository, newest first — what you look at before
  # deciding which one to restore from. Another host's backup is listed by
  # that host, which has its repository.
  cmd_list() {
    local name="" json=0 arg repo out count i
    for arg in "$@"; do
      case "$arg" in
        --json) json=1 ;;
        -*) : ;;
        *) [ -n "$name" ] || name="$arg" ;;
      esac
    done

    if ! backup_exists "$name" && [ -n "$name" ]; then
      load_registry
      if find_owner backups "$name" 2>/dev/null && [ "$FOUND_HOST" != "$SYNC_HOST" ]; then
        if [ "$json" = 1 ]; then
          host_run "$FOUND_HOST" quiet list "$FOUND_NAME" --json
        else
          host_run "$FOUND_HOST" tty list "$FOUND_NAME"
        fi
        return $?
      fi
    fi
    require_backup "$name" || return 1
    repo="$(backup_field "$name" repository)"
    borg_env "$name"

    if ! out="$(borg list --json "$repo" 2>&1)"; then
      fail "could not read $repo"
      printf '%s\n' "$out" | tail -2 >&2
      return 1
    fi

    if [ "$json" = 1 ]; then
      jq '.archives | reverse' <<< "$out"
      return 0
    fi

    count="$(jq '.archives | length' <<< "$out")"

    table_begin "$name archives"
    table_columns archive created id
    table_align l l l
    table_empty "no archives yet — the first run creates one"

    # borg lists oldest first; the newest is what you are usually after.
    for ((i = count - 1; i >= 0; i--)); do
      table_row \
        "$(jq -r ".archives[$i].name" <<< "$out")" \
        "$(relative_time "$(jq -r ".archives[$i].start" <<< "$out")")" \
        "$(cell dim "$(jq -r ".archives[$i].id[0:12]" <<< "$out")")"
    done

    table_end
  }

  # --- running something now ----------------------------------------------------
  #
  # A manual run is the timer's run started early: the same unit, so the same
  # runner, the same checks and the same records — and systemd will not start
  # it twice if the timer fires meanwhile. While it runs, the records it
  # writes are shown as they arrive; the runner itself prints nothing.

  # The records of one pair or backup that arrive in the log file, as short
  # lines, until shortly after process <pid> is gone.
  follow_run() {
    local name="$1" pid="$2"
    [ -n "''${MATRIX_LOG_FILE:-}" ] || return 0
    tail -n 0 -F --pid="$pid" "$MATRIX_LOG_FILE" 2>/dev/null \
      | jq -R --unbuffered -r --arg n "$name" '
          fromjson? | select(.name == $n)
          | [ .status,
              ( if (.log // "") != "" then .log
                elif (.total // "") != "" then "\(.total) file(s)\(if (.size // "") != "" then ", \(.size) MB" else "" end)"
                else ((.source // "") + (if .target then " -> " + .target else "" end)) end ) ]
          | @tsv' 2>/dev/null \
      | while IFS=$'\t' read -r st text; do
          printf '  %s%-7s%s %s\n' "$(color_for "$(log_role_for "$st")")" "$st" "$C_RESET" "$text"
        done || true
  }

  # Start one of this host's units and stay with it until it is done. A
  # runner path is the fallback for a build with no units (the smoke tests).
  #
  # The follower watches a stand-in process rather than the run itself: a
  # child that has exited stays a zombie until it is waited for, and `tail
  # --pid` counts a zombie as alive, so following the run directly would
  # wait forever. The stand-in is killed and reaped once the run is done, and
  # killed on any exit (Ctrl+C included), so nothing is left behind.
  run_unit_now() {
    local unit="$1" name="$2" runner="''${3:-}" use_unit=0 rc=0 guard follower
    if systemctl --user cat "$unit" >/dev/null 2>&1; then
      use_unit=1
      case "$(systemctl --user is-active "$unit" 2>/dev/null || true)" in
        activating | active) note "$name is running already; following that run until it ends" ;;
        *) note "starting $name — Ctrl+C stops watching, not the run" ;;
      esac
    elif [ -n "$runner" ] && [ -x "$runner" ]; then
      note "running $name"
    else
      fail "$name has no unit on $SYNC_HOST ($unit)"
      return 1
    fi

    sleep 2147483647 &
    guard=$!
    # shellcheck disable=SC2064
    trap "kill $guard 2>/dev/null || true" EXIT
    follow_run "$name" "$guard" &
    follower=$!

    if [ "$use_unit" = 1 ]; then
      systemctl --user start "$unit" || rc=$?
    else
      "$runner" || rc=$?
    fi

    # A moment for the last records to reach the screen, then the follower
    # ends by itself.
    sleep 1
    kill "$guard" 2>/dev/null || true
    wait "$guard" 2>/dev/null || true
    wait "$follower" 2>/dev/null || true
    trap - EXIT

    if [ "$rc" -eq 0 ]; then
      printf '%s\n' "$(cell success "finished: $name")"
      return 0
    fi
    fail "$name did not finish cleanly (exit $rc)"
    printf 'its full output: journalctl --user -u %s -n 30\n' "$unit" >&2
    return 1
  }

  # `manual-sync [<pair>]`: one pair, now, on the host that runs it.
  cmd_manual_sync() {
    local want="" arg
    for arg in "$@"; do case "$arg" in -*) : ;; *) [ -n "$want" ] || want="$arg" ;; esac; done
    load_registry

    if [ -z "$want" ]; then
      pick_entry pairs "Which pair should sync now" \
        '"\(if .source.host then "\(.source.host):" else "" end)\(.source.path) -> \(if .target.host then "\(.target.host):" else "" end)\(.target.path)  \(.interval | if startswith("inotify:") then "on change, else every " + ltrimstr("inotify:") else "every " + . end)"' \
        || { no_menu "manual-sync <pair>"; return 1; }
    else
      find_owner pairs "$want" || return 1
    fi

    if [ "$FOUND_HOST" != "$SYNC_HOST" ]; then
      host_run "$FOUND_HOST" tty manual-sync "$FOUND_NAME"
      return $?
    fi
    run_unit_now "matrix-sync-backup-manager-sync-$FOUND_NAME.service" "$FOUND_NAME"
  }

  # Every host's backups with their archives, for manual-backup's list: this
  # host's repositories read here, every other host asked over SSH, all at
  # once. A host that does not answer still has its backups listed, with why
  # the archives are missing.
  backup_menu_lines() {
    local dir host answer
    dir="$(mktemp -d)"
    for host in $(registry_hosts); do
      [ "$(jq --arg h "$host" '(.hosts[$h].backups // []) | length' <<< "$REGISTRY_JSON")" = 0 ] && continue
      if [ "$host" = "$SYNC_HOST" ]; then
        cmd_backups --json --archives > "$dir/$host.json" 2>/dev/null &
      else
        host_run "$host" quiet backups --json --archives > "$dir/$host.json" 2>/dev/null &
      fi
    done
    wait || true

    for host in $(registry_hosts); do
      answer="$(cat "$dir/$host.json" 2>/dev/null || true)"
      jq -e '.backups' <<< "$answer" >/dev/null 2>&1 || answer='{"backups":[]}'
      jq -r --arg h "$host" --argjson answer "$answer" '
        (.hosts[$h].backups // [])[] as $b
        | ($answer.backups | map(select(.name == $b.name)) | first) as $a
        | [ $h, $b.name,
            (if $a == null then "" else ($a.archives.error // "") end),
            (if $a == null then "" else (($a.archives.count // 0) | tostring) end),
            (if $a == null then "" else ($a.archives.newest // "") end),
            $b.source ]
        | join("\u001f")' <<< "$REGISTRY_JSON"
    done
    rm -rf "$dir"
  }

  # `manual-backup [<backup>]`: one backup, now, on the host that runs it.
  cmd_manual_backup() {
    local want="" arg host name error count newest source text choice
    local -a hosts=() names=() lines=()
    for arg in "$@"; do case "$arg" in -*) : ;; *) [ -n "$want" ] || want="$arg" ;; esac; done
    load_registry

    if [ -z "$want" ]; then
      prompt_has_tty || { fail "no terminal to show the list on"; no_menu "manual-backup <backup>"; return 1; }
      note "reading every backup's archives (a sleeping disk takes a moment)…"
      # Fields split on US, not tab: tab is whitespace to `read`, so an empty
      # field between two tabs would vanish and shift the rest along.
      while IFS=$'\x1f' read -r host name error count newest source; do
        [ -n "$name" ] || continue
        if [ -n "$error" ]; then text="archives: $(truncate_tail "$error" 40)"
        elif [ -z "$count" ]; then text="archives: no answer from $host"
        elif [ "$count" = 0 ]; then text="no archives yet"
        else text="$count archives, newest $(relative_time "$newest")"
        fi
        hosts+=("$host")
        names+=("$name")
        lines+=("$(printf '%-15s %-28s %-34s %s' "$host" "$name" "$text" "$source")")
      done < <(backup_menu_lines)
      if [ "''${#lines[@]}" -eq 0 ]; then
        fail "no host has any backups"
        return 1
      fi
      choice="$(prompt_choice "Which backup should run now" "''${lines[@]}")" || return 1
      FOUND_HOST="''${hosts[$((choice - 1))]}"
      FOUND_NAME="''${names[$((choice - 1))]}"
    else
      find_owner backups "$want" || return 1
    fi

    if [ "$FOUND_HOST" != "$SYNC_HOST" ]; then
      host_run "$FOUND_HOST" tty manual-backup "$FOUND_NAME"
      return $?
    fi
    run_unit_now "matrix-sync-backup-manager-backup-$FOUND_NAME.service" "$FOUND_NAME" \
      "$(jq -r --arg n "$FOUND_NAME" '.runners[$n] // ""' "$SERAPH_BACKUPS")"
  }

  # --- pausing around a restore -----------------------------------------------
  #
  # A restore writes the very paths a sync or backup reads and writes. If a unit
  # fires halfway through, the two fight: rsync can copy a half-restored tree
  # back over the good copy, and borg can archive a directory that is briefly
  # inconsistent. So the relevant units are stopped for the duration and started
  # again afterwards, whatever the outcome.
  #
  # `systemctl --user` throughout: these are the user's own units. Plain
  # `systemctl` asked the system manager, found none of them, and paused
  # nothing.

  SERAPH_PAUSED=""

  # The unit's timer too: stopping only the service let the timer start it
  # again halfway through the restore.
  sync-backup-manager_units_for() {
    local kind="$1" name="$2"
    case "$kind" in
      pair) printf 'matrix-sync-backup-manager-sync-%s.service matrix-sync-backup-manager-watch-%s.service matrix-sync-backup-manager-sync-%s.timer' "$name" "$name" "$name" ;;
      backup) printf 'matrix-sync-backup-manager-backup-%s.service matrix-sync-backup-manager-backup-%s.timer' "$name" "$name" ;;
    esac
  }

  # Running, for a unit here: "active" for a timer or the watcher, but
  # "activating" for a oneshot sync or backup, which is what those show for as
  # long as they run. `is-active` alone never saw a running oneshot.
  sync-backup-manager_running() {
    case "$(systemctl --user is-active "$1" 2>/dev/null || true)" in
      active | activating | reloading) return 0 ;;
      *) return 1 ;;
    esac
  }

  # Backup units running right now, if any. `--plain --no-legend` so the
  # output is unit names and nothing else; a system with no backups at all
  # prints nothing rather than failing.
  sync-backup-manager_active_backups() {
    systemctl --user list-units --state=active,activating --plain --no-legend \
      'matrix-sync-backup-manager-backup-*.service' 2>/dev/null \
      | while read -r unit _rest; do printf '%s\n' "$unit"; done
  }

  sync-backup-manager_pause() {
    local unit
    SERAPH_PAUSED=""
    # The unit being restored, plus any backup that happens to be mid-run:
    # a backup reads the same tree, so one firing during a restore would
    # archive a half-restored directory and call it the good copy. Only
    # already-running backups are touched, so this costs nothing in the
    # normal case where none is active.
    for unit in $(sync-backup-manager_units_for "$1" "$2") $(sync-backup-manager_active_backups); do
      # Only units that exist and are actually running need stopping, and only
      # those should be started again — restarting something that was disabled
      # would be a side effect nobody asked for.
      case " $SERAPH_PAUSED " in *" $unit "*) continue ;; esac
      if sync-backup-manager_running "$unit"; then
        if systemctl --user stop "$unit" 2>/dev/null; then
          SERAPH_PAUSED="$SERAPH_PAUSED $unit"
          note "paused $unit for the restore"
        else
          warn "could not pause $unit; it may write to the same files during the restore"
        fi
      fi
    done
  }

  # --no-block: starting a oneshot otherwise waits for the whole run, so a
  # restore that had interrupted a backup would sit there until the backup
  # finished all over again.
  sync-backup-manager_resume() {
    local unit
    for unit in $SERAPH_PAUSED; do
      systemctl --user start --no-block "$unit" 2>/dev/null || warn "could not restart $unit"
    done
    SERAPH_PAUSED=""
  }

  # Put an archive back exactly where it was taken from.
  #
  # borg stores paths with the leading slash stripped, so extracting from / lands
  # every file at its original absolute path. Existing files are overwritten —
  # that is the point: a restore is for when what is on disk is wrong.
  cmd_restore() {
    local name="''${1:-}" archive="''${2:-}" repo
    require_backup "$name" || return 1

    if [ -z "$archive" ]; then
      fail "which archive? try: matrix sync list $name, or matrix sync restore-backup $name to pick one"
      return 1
    fi

    repo="$(backup_field "$name" repository)"
    borg_env "$name"

    log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command restore \
      --status started --name "$name" --source "$repo::$archive" --log "to its original locations"
    note "restoring $repo::$archive over its original locations"

    # This backup's own units stop for the restore, like a pair's do below.
    sync-backup-manager_pause backup "$name"
    trap 'sync-backup-manager_resume' EXIT INT TERM

    # --list so the caller sees what was written rather than a silent success;
    # a restore that overwrites should say what it touched. The last lines are
    # kept for the record, which says why a failed one failed.
    local out rc=0
    out="$( (cd / && borg extract --list "$repo::$archive") 2>&1 | tee /dev/stderr | tail -n 5)" || rc=$?
    sync-backup-manager_resume; trap - EXIT INT TERM
    if [ "$rc" -eq 0 ]; then
      log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command restore \
        --status success --name "$name" --source "$repo::$archive" --log "restored to its original locations" --alert
      printf '%s\n' "$(cell success "restored $archive")"
    else
      log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command restore \
        --status fail --name "$name" --source "$repo::$archive" \
        --log "borg extract exited $rc: $(printf '%s' "$out" | grep -v '^$' | tail -2 | tr '\n' ' ')" --alert
      fail "restore failed"
      return 1
    fi
  }

  # `restore-backup [<backup> [<archive>]] [--yes]`: the questions around
  # cmd_restore. Another host's backup is restored on that host, which has
  # its repository and whose files the archive holds.
  cmd_restore_backup() {
    local want="" archive="" yes=0 arg choice out count i
    local -a forward=() archives=() lines=()
    for arg in "$@"; do
      case "$arg" in
        -y | --yes) yes=1 ;;
        -*) : ;;
        *) if [ -z "$want" ]; then want="$arg"; elif [ -z "$archive" ]; then archive="$arg"; fi ;;
      esac
    done
    load_registry

    if [ -z "$want" ]; then
      pick_entry backups "Which backup should be restored" '"\(.source)  from \(.repository)"' \
        || { no_menu "restore-backup <backup> <archive>"; return 1; }
    else
      find_owner backups "$want" || return 1
    fi

    if [ "$FOUND_HOST" != "$SYNC_HOST" ]; then
      forward=(restore-backup "$FOUND_NAME")
      [ -n "$archive" ] && forward+=("$archive")
      [ "$yes" = 1 ] && forward+=(--yes)
      host_run "$FOUND_HOST" tty "''${forward[@]}"
      return $?
    fi

    if [ -z "$archive" ]; then
      borg_env "$FOUND_NAME"
      note "reading the archives of $FOUND_NAME…"
      if ! out="$(borg list --json "$(backup_field "$FOUND_NAME" repository)" 2>&1)"; then
        fail "could not read the archives of $FOUND_NAME"
        printf '%s\n' "$out" | tail -2 >&2
        return 1
      fi
      count="$(jq '.archives | length' <<< "$out")"
      if [ "$count" -eq 0 ]; then
        fail "$FOUND_NAME has no archives yet"
        return 1
      fi
      for ((i = count - 1; i >= 0; i--)); do
        archives+=("$(jq -r ".archives[$i].name" <<< "$out")")
        lines+=("$(printf '%-48s %s' "$(jq -r ".archives[$i].name" <<< "$out")" \
          "$(relative_time "$(jq -r ".archives[$i].start" <<< "$out")")")")
      done
      choice="$(prompt_choice "Which archive of $FOUND_NAME" "''${lines[@]}")" \
        || { no_menu "restore-backup $FOUND_NAME <archive>"; return 1; }
      archive="''${archives[$((choice - 1))]}"
    fi

    if [ "$yes" != 1 ] && ! prompt_yes_no "Restore $archive over its original locations on $SYNC_HOST? What is there now is overwritten" n; then
      note "nothing was restored"
      return 1
    fi
    cmd_restore "$FOUND_NAME" "$archive"
  }

  # Restore a sync pair: copy the target back over the source.
  #
  # A pair normally runs source -> target, so the target is the surviving copy
  # when the source is lost or wrong. This is that run in reverse, and it
  # overwrites — same reasoning as a backup restore.
  cmd_restore_pair() {
    local name="''${1:-}" src dst out

    if [ -z "$name" ]; then
      fail "which pair? try: matrix sync pairs, or matrix sync restore-sync to pick one"
      return 1
    fi
    if [ -z "$(pair_field "$name" name)" ]; then
      fail "no pair named $name"
      printf 'known: %s\n' "$(jq -r '[.pairs[].name] | join(", ")' "$SERAPH_PAIRS" 2>/dev/null || true)" >&2
      return 1
    fi

    src="$(pair_location "$name" source)"
    dst="$(pair_location "$name" target)"

    log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command restore \
      --status started --name "$name" --source "$dst" --target "$src" \
      --log "restoring target over source"
    note "restoring $dst over $src"

    sync-backup-manager_pause pair "$name"
    trap 'sync-backup-manager_resume' EXIT INT TERM

    # Trailing slashes on both sides: copy the contents of the target into the
    # source, rather than nesting the target inside it.
    if out="$(rsync -avz --mkpath "$dst/" "$src/" 2>&1)"; then
      sync-backup-manager_resume; trap - EXIT INT TERM
      log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command restore \
        --status success --name "$name" --source "$dst" --target "$src" --log "restored target over source" --alert
      printf '%s\n' "$(cell success "restored $name")"
    else
      sync-backup-manager_resume; trap - EXIT INT TERM
      log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command restore \
        --status fail --name "$name" --source "$dst" --target "$src" \
        --log "$(printf '%s' "$out" | tail -2 | tr '\n' ' ')" --alert
      fail "restore failed"
      return 1
    fi
  }

  # `restore-sync [<pair>] [--yes]`: the questions around cmd_restore_pair.
  cmd_restore_sync() {
    local want="" yes=0 arg
    local -a forward=()
    for arg in "$@"; do
      case "$arg" in
        -y | --yes) yes=1 ;;
        -*) : ;;
        *) [ -n "$want" ] || want="$arg" ;;
      esac
    done
    load_registry

    if [ -z "$want" ]; then
      pick_entry pairs "Which pair should be restored (target copied back over source)" \
        '"\(if .target.host then "\(.target.host):" else "" end)\(.target.path) -> \(if .source.host then "\(.source.host):" else "" end)\(.source.path)"' \
        || { no_menu "restore-sync <pair>"; return 1; }
    else
      find_owner pairs "$want" || return 1
    fi

    if [ "$FOUND_HOST" != "$SYNC_HOST" ]; then
      forward=(restore-sync "$FOUND_NAME")
      [ "$yes" = 1 ] && forward+=(--yes)
      host_run "$FOUND_HOST" tty "''${forward[@]}"
      return $?
    fi

    if [ "$yes" != 1 ] && ! prompt_yes_no "Copy $(pair_location "$FOUND_NAME" target) back over $(pair_location "$FOUND_NAME" source) on $SYNC_HOST? Files in the source are overwritten" n; then
      note "nothing was restored"
      return 1
    fi
    cmd_restore_pair "$FOUND_NAME"
  }

  pair_field() {
    jq -r --arg n "$1" --arg f "$2" '.pairs[] | select(.name == $n) | .[$f] // ""' "$SERAPH_PAIRS" 2>/dev/null || true
  }

  # "host:path" when the side is remote, plain path when it is local — the form
  # rsync wants either way.
  pair_location() {
    local name="$1" side="$2" host path
    host="$(jq -r --arg n "$name" --arg s "$side" '.pairs[] | select(.name == $n) | .[$s].host // ""' "$SERAPH_PAIRS")"
    path="$(jq -r --arg n "$name" --arg s "$side" '.pairs[] | select(.name == $n) | .[$s].path' "$SERAPH_PAIRS")"
    if [ -n "$host" ]; then printf '%s:%s' "$host" "$path"; else printf '%s' "$path"; fi
  }

  # --- drives ------------------------------------------------------------------

  # The drive checks (drive-lib.nix) report through this: on screen, and as a
  # record like the runs write, since a remount is a real action.
  DRIVE_LOG_NAME=""
  drive_log() {
    local st="$1" text="$2"; shift 2
    log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager \
      --command drive --status "$st" --name "$DRIVE_LOG_NAME" --log "$text" "$@"
    printf '  %s%-7s%s %s\n' "$(color_for "$(log_role_for "$st")")" "$st" "$C_RESET" "$text" >&2
  }

  # `drives [--recover] [--json]`: the drives this host's pairs and backups
  # need (requireMount), checked the way a run checks them before writing.
  # That mounts an idle auto-mounted drive, which unmounts again on its own.
  cmd_drives() {
    local recover=0 json=0 arg mnt rc state fstype free helper users started took all="[]" bad=0
    local auto idle
    for arg in "$@"; do
      case "$arg" in
        --recover) recover=1 ;;
        --json) json=1 ;;
      esac
    done

    local -a mounts=()
    mapfile -t mounts < <(
      { jq -r '.pairs[]?.requireMount // empty' "$SERAPH_PAIRS" 2>/dev/null
        jq -r '.backups[]?.requireMount // empty' "$SERAPH_BACKUPS" 2>/dev/null; } | grep -v '^$' | sort -u || true)

    for mnt in "''${mounts[@]}"; do
      DRIVE_LOG_NAME="$mnt"
      rc=0
      started="$SECONDS"
      drive_probe "$mnt" || rc=$?
      if [ "$rc" -ne 0 ] && [ "$recover" = 1 ]; then
        drive_log fail "$DRIVE_FAULT"
        if drive_recover "$mnt"; then rc=0; else rc=2; fi
      fi
      took=$((SECONDS - started))
      # Mounted only while used (services.drive-automount): after how long
      # idle it is unmounted again.
      auto=no
      if drive_automount_declared "$mnt"; then
        idle="$(drive_fstab_option "$mnt" x-systemd.idle-timeout || true)"
        auto="''${idle:+after $idle idle}"
        auto="''${auto:-yes, never unmounted}"
      fi
      case "$rc" in
        0) state="works" ;;
        1)
          if drive_automount_active "$mnt"; then
            state="disk not plugged in"
          elif drive_automount_declared "$mnt"; then
            state="not mounted, automount not running"
          else
            state="not mounted"
          fi
          ;;
        *) state="broken: $DRIVE_FAULT" ;;
      esac
      [ "$rc" -eq 0 ] || bad=1
      # Type and free space ask the mounted drive. An idle auto-mounted one
      # whose probe failed is not asked: df would wait for its disk.
      fstype="" free=""
      if drive_mounted "$mnt" || ! drive_automount_active "$mnt"; then
        fstype="$(findmnt --nocanonicalize -rn -t noautofs -o FSTYPE --mountpoint "$mnt" 2>/dev/null | tail -n 1 || true)"
        [ -n "$fstype" ] || fstype="$(findmnt -n -o FSTYPE --target "$mnt" 2>/dev/null || true)"
        free="$(df -h --output=avail "$mnt" 2>/dev/null | tail -n 1 | tr -d ' ' || true)"
      fi
      if drive_recoverable "$mnt"; then helper=yes; else helper=no; fi
      users="$( { jq -r --arg m "$mnt" '.pairs[]? | select(.requireMount == $m) | .name' "$SERAPH_PAIRS" 2>/dev/null
                  jq -r --arg m "$mnt" '.backups[]? | select(.requireMount == $m) | .name' "$SERAPH_BACKUPS" 2>/dev/null; } | paste -sd' ' - || true)"
      all="$(jq -c --arg m "$mnt" --arg s "$state" --argjson ok "$([ "$rc" -eq 0 ] && echo true || echo false)" \
        --arg f "$fstype" --arg free "$free" --arg h "$helper" --arg u "$users" --argjson t "$took" \
        --arg a "$auto" \
        '. + [{ mount: $m, works: $ok, state: $s, fstype: $f, free: $free, remountHelper: ($h == "yes"),
                autoMount: $a, seconds: $t, usedBy: ($u | split(" ") | map(select(. != ""))) }]' <<< "$all")"
    done

    if [ "$json" = 1 ]; then
      jq . <<< "$all"
      [ "$bad" = 0 ]
      return
    fi

    table_begin "drives · $SYNC_HOST"
    table_columns drive state took type free remount auto-mount "used by"
    table_empty "no pair or backup here needs a drive (requireMount)" success
    local count i entry role
    count="$(jq 'length' <<< "$all")"
    for ((i = 0; i < count; i++)); do
      entry="$(jq -c ".[$i]" <<< "$all")"
      role=success
      [ "$(jq -r '.works' <<< "$entry")" = true ] || role=error
      table_row \
        "$(cell bold "$(jq -r '.mount' <<< "$entry")")" \
        "$(cell "$role" "$(jq -r '.state' <<< "$entry")")" \
        "$(jq -r '"\(.seconds)s"' <<< "$entry")" \
        "$(jq -r '.fstype' <<< "$entry")" \
        "$(jq -r '.free' <<< "$entry")" \
        "$(jq -r 'if .remountHelper then "yes" else "no" end' <<< "$entry")" \
        "$(jq -r '.autoMount' <<< "$entry")" \
        "$(cell dim "$(jq -r '.usedBy | join(" ")' <<< "$entry")")"
    done
    table_end
    if [ "$bad" = 1 ] && [ "$recover" = 0 ]; then
      note "to try remounting: matrix sync drives --recover"
    fi
    [ "$bad" = 0 ]
  }

  # --- pausing every sync -----------------------------------------------------
  #
  # A machine is paused while ~/$SYNC_PAUSE_FILE is in its user's home
  # (sync-pause-helper.nix): its pairs, backups, git-sync and vdirsyncer skip
  # their runs, a pair also skips while any other machine it touches is
  # paused, and Syncthing stops (on the phone its guard pauses every device).
  # pause, resume and paused go round every machine this flake builds
  # ($SYNC_FLEET), or the ones named: this one directly, another computer
  # through its own `matrix sync`, the phone through its pause file over SSH.
  # Each machine answers with one JSON object, and the table is made of those.

  fleet_hosts() {
    jq -r --arg here "$SYNC_HOST" \
      '.hosts | keys | sort_by(if . == $here then "" else . end) | .[]' "$SYNC_FLEET"
  }

  # { host, reached, paused, since, did }; reached: whether it answered.
  pause_answer() {
    jq -cn --arg host "$1" --argjson reached "$2" --argjson paused "$3" --arg since "$4" --arg did "$5" \
      '{ host: $host, reached: $reached, paused: $paused, since: $since, did: $did }'
  }

  # This machine: pause, resume or state. $2 is the machine that asked.
  pause_here() {
    local action="$1" from="$2" file="$HOME/$SYNC_PAUSE_FILE" paused=false since="" did="" unit stopped=0
    if [ -e "$file" ]; then
      paused=true
      since="$(cat "$file" 2>/dev/null || true)"
    fi
    case "$action" in
      pause)
        if [ "$paused" = true ]; then
          did="already paused"
        else
          mkdir -p "$(dirname "$file")"
          since="$(date -Iseconds) from $from"
          printf '%s\n' "$since" > "$file"
          paused=true
          # Runs going on now stop; their timers find the file and skip.
          while read -r unit _; do
            [ -n "$unit" ] || continue
            if systemctl --user stop "$unit" 2>/dev/null; then stopped=$((stopped + 1)); fi
          done < <(systemctl --user list-units --state=active,activating --plain --no-legend \
            'matrix-sync-backup-manager-sync-*.service' 'matrix-sync-backup-manager-backup-*.service' \
            'git-sync-*.service' 'vdirsyncer-sync.service' 2>/dev/null || true)
          # Syncthing stops, and its units do not start while the file is there.
          if systemctl --user cat syncthing.service >/dev/null 2>&1; then
            systemctl --user stop syncthing.service 2>/dev/null || true
          fi
          did="paused"
          if [ "$stopped" -gt 0 ]; then did="paused; stopped $stopped run(s) going on"; fi
          log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command pause \
            --status warn --name "every sync" \
            --log "paused from $from: pairs, backups, Syncthing, git-sync and vdirsyncer wait for matrix sync resume" >&2
        fi
        ;;
      resume)
        if [ "$paused" = false ]; then
          did="was not paused"
        else
          rm -f "$file"
          paused=false
          since=""
          for unit in syncthing.service syncthing-init.service; do
            if systemctl --user cat "$unit" >/dev/null 2>&1; then
              systemctl --user start --no-block "$unit" 2>/dev/null || true
            fi
          done
          did="running again; each pair and backup at its next time"
          log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager --command resume \
            --status success --name "every sync" --log "resumed from $from" >&2
        fi
        ;;
    esac
    pause_answer "$SYNC_HOST" true "$paused" "$since" "$did"
  }

  # Another machine. A computer answers through its own matrix sync, as this
  # one does; the phone, which has none, through its pause file, in a small
  # sh program over SSH. One that cannot be asked answers reached: false.
  pause_there() {
    local action="$1" host="$2" target port kind remote out err errfile rc=0 since program word rest answer
    target="$(jq -r --arg h "$host" '.hosts[$h].ssh | "\(.user)@\(.ip)"' "$SYNC_FLEET")"
    port="$(jq -r --arg h "$host" '.hosts[$h].ssh.port // 22' "$SYNC_FLEET")"
    kind="$(jq -r --arg h "$host" '.hosts[$h].kind' "$SYNC_FLEET")"
    since="$(date -Iseconds) from $SYNC_HOST"
    if [ "$kind" = nixos ]; then
      case "$action" in state) word=paused ;; *) word="$action" ;; esac
      remote="SYNC_PAUSE_FROM=$(printf '%q' "$SYNC_HOST") $(printf '%q ' /run/current-system/sw/bin/matrix sync "$word" "$host" --json)"
    else
      # The program runs on the phone, so its `$` are the phone shell's.
      # shellcheck disable=SC2016
      case "$action" in
        pause) program='f="$HOME/$1"; if [ -e "$f" ]; then echo "already|$(cat "$f")"; else mkdir -p "''${f%/*}" && printf "%s\n" "$2" > "$f" && echo "paused|$2"; fi' ;;
        resume) program='f="$HOME/$1"; if [ -e "$f" ]; then rm -f "$f" && echo "resumed|"; else echo "running|"; fi' ;;
        state) program='f="$HOME/$1"; if [ -e "$f" ]; then echo "paused|$(cat "$f")"; else echo "running|"; fi' ;;
      esac
      remote="$(printf '%q ' sh -c "$program" sh "$SYNC_PAUSE_FILE" "$since")"
    fi
    # The answer on stdout, anything else (SSH's own warnings, the far
    # side's errors) apart, so a first "Permanently added" line cannot spoil
    # the JSON. Expanded here on purpose: $remote is already quoted for the
    # far side.
    errfile="$(mktemp)"
    # shellcheck disable=SC2029
    out="$(ssh -o ConnectTimeout=10 -o BatchMode=yes -o StrictHostKeyChecking=accept-new -p "$port" "$target" "$remote" 2>"$errfile")" || rc=$?
    err="$(tail -n 1 "$errfile")"
    rm -f "$errfile"
    if [ "$rc" -eq 255 ]; then
      pause_answer "$host" false false "" "could not reach it over SSH: $err"
      return 0
    fi
    if [ "$kind" = nixos ]; then
      if answer="$(jq -ce '.[0] | select(type == "object")' <<< "$out" 2>/dev/null)"; then
        printf '%s\n' "$answer"
      else
        pause_answer "$host" false false "" "its matrix sync has no pause yet (rebuild it): ''${err:-$out}"
      fi
      return 0
    fi
    word="''${out%%|*}"
    rest="''${out#*|}"
    case "$word" in
      paused)
        if [ "$action" = pause ]; then
          pause_answer "$host" true true "$rest" "paused; its Syncthing guard pauses every device within seconds"
        else
          pause_answer "$host" true true "$rest" ""
        fi
        ;;
      already) pause_answer "$host" true true "$rest" "already paused" ;;
      resumed) pause_answer "$host" true false "" "running again; its Syncthing guard within seconds" ;;
      running)
        if [ "$action" = resume ]; then
          pause_answer "$host" true false "" "was not paused"
        else
          pause_answer "$host" true false "" ""
        fi
        ;;
      *) pause_answer "$host" false false "" "no answer: ''${err:-$out}" ;;
    esac
  }

  # `pause`, `resume`, `paused` [<host>…] [--json]: every machine, or those named.
  cmd_pause() {
    local action="$1" json=0 arg host answer answers="[]" rc=0 count i entry role state
    shift
    local -a hosts=()
    for arg in "$@"; do
      case "$arg" in
        --json) json=1 ;;
        -*) fail "unknown option: $arg"; return 1 ;;
        *) hosts+=("$arg") ;;
      esac
    done
    if [ "''${#hosts[@]}" -eq 0 ]; then
      mapfile -t hosts < <(fleet_hosts)
    fi
    for host in "''${hosts[@]}"; do
      if [ "$host" = "$SYNC_HOST" ]; then
        answer="$(pause_here "$action" "''${SYNC_PAUSE_FROM:-$SYNC_HOST}")"
      elif jq -e --arg h "$host" '.hosts[$h]' "$SYNC_FLEET" >/dev/null 2>&1; then
        answer="$(pause_there "$action" "$host")"
      else
        fail "no machine named $host; this flake builds: $(fleet_hosts | paste -sd' ' -)"
        return 1
      fi
      [ "$(jq -r '.reached' <<< "$answer")" = true ] || rc=1
      answers="$(jq -c --argjson a "$answer" '. + [$a]' <<< "$answers")"
    done

    if [ "$json" = 1 ]; then
      jq . <<< "$answers"
      return "$rc"
    fi

    case "$action" in
      pause) table_begin "pause every sync" ;;
      resume) table_begin "resume every sync" ;;
      *) table_begin "every sync, paused or running" ;;
    esac
    table_columns machine sync since note
    count="$(jq 'length' <<< "$answers")"
    for ((i = 0; i < count; i++)); do
      entry="$(jq -c ".[$i]" <<< "$answers")"
      if [ "$(jq -r '.reached' <<< "$entry")" != true ]; then
        role=error
        state="?"
      elif [ "$(jq -r '.paused' <<< "$entry")" = true ]; then
        role=warning
        state="paused"
      else
        role=success
        state="running"
      fi
      table_row \
        "$(cell bold "$(jq -r '.host' <<< "$entry")")" \
        "$(cell "$role" "$state")" \
        "$(jq -r '.since' <<< "$entry")" \
        "$(cell dim "$(jq -r '.did' <<< "$entry")")"
    done
    table_end
    return "$rc"
  }

  if help_wanted "$@"; then
    help_output "$@"
    exit 0
  fi

  case "''${1:-}" in
    "") help_output ;;
    --json) help_output --json ;;
    config) shift; cmd_config "$@" ;;
    pairs) shift; cmd_pairs "$@" ;;
    backups) shift; cmd_backups "$@" ;;
    list) shift; cmd_list "$@" ;;
    drives) shift; cmd_drives "$@" ;;
    manual-sync) shift; cmd_manual_sync "$@" ;;
    # `backup <name>` is what this was called before there was a list to pick
    # from; scripts and muscle memory still use it.
    manual-backup | backup) shift; cmd_manual_backup "$@" ;;
    restore-backup) shift; cmd_restore_backup "$@" ;;
    restore-sync) shift; cmd_restore_sync "$@" ;;
    restore) shift; cmd_restore "$@" ;;
    restore-pair) shift; cmd_restore_pair "$@" ;;
    pause) shift; cmd_pause pause "$@" ;;
    resume) shift; cmd_pause resume "$@" ;;
    paused) shift; cmd_pause state "$@" ;;
    *)
      fail "unknown command: $1"
      echo >&2
      help_output >&2
      exit 1
      ;;
  esac
''
