# mirror-script — `sm music mirror`: keeps a copy of the library on the phone
# the same as the library itself. Runs where the library is (mjolnir).
# Returns bash functions; default.nix adds them to `sm` (extraLibs).
{ ... }:

''

  # --- the mirror -------------------------------------------------------------
  #
  # The library lives on one machine and the phone carries a copy of it. Each
  # run makes the copy match:
  #
  #   copy     a song the phone lacks, or holds at another size or time, is
  #            sent; whatever made the two differ, the library's copy wins
  #   delete   a song the library dropped (a duplicate removed, a folder
  #            folded, a broken copy reinstalled under a new name) goes from
  #            the phone as well
  #   adopt    a song that turned up on the phone by itself is copied into
  #            the library, never deleted
  #   check    every few hours a slice of the songs is compared byte by byte,
  #            which finds the copy damaged in place: right size, right time,
  #            wrong bytes
  #
  # What is waiting for the phone is worked out fresh each run, by comparing
  # both sides, rather than kept in a queue file. A copy cut off half way, a
  # phone away for a week, a song replaced twice: each is simply still
  # different next time, so nothing can drop out of a list. Songs go over in
  # parts of half a gigabyte with the phone checked before each part, so a
  # phone that leaves the Wi-Fi stops the copy instead of spending its data.
  #
  # The phone's playlists are its own (MPD saves them there). They are copied
  # here as a backup; an entry pointing at a song that has moved is pointed at
  # where it is now; and the "(deezer) …" playlists `sm music lists` writes go
  # the other way.

  SM_MIRROR_STATE="$SM_STATE_DIR/music-mirror.json"
  # The songs the phone was last made to match: a song on the phone that is
  # listed here and gone from the library was deleted from the library, while
  # one not listed here is new on the phone.
  SM_MIRROR_FILES="$SM_STATE_DIR/music-mirror-files.txt"
  # "<song>\t<when it was last compared byte by byte>"
  SM_MIRROR_CHECKED="$SM_STATE_DIR/music-mirror-checked.tsv"
  # Where a song is written on the phone until it is whole. Cleared at the
  # start of a run, so an interrupted copy leaves nothing behind.
  SM_MIRROR_INCOMING=".sm-incoming"
  SM_MIRROR_PART_MB=512

  # Counters the steps below leave for the run to report. Globals, because
  # the steps run in this shell: a $(…) around them would lose what they set.
  SM_MIRROR_SENT=0
  SM_MIRROR_BYTES=0
  SM_MIRROR_STOPPED=""
  SM_MIRROR_FIXED=0
  SM_MIRROR_COMPARED=0
  SM_MIRROR_PL_FIXED=0
  SM_MIRROR_PL_DEAD=0

  sm_mirror_ready() {
    if [ -z "$SM_MIRROR_TARGET" ]; then
      fail "no mirror is set up on this machine"
      note "it runs on the machine that holds the library: services.storage-manager.music.mirror"
      return 1
    fi
    if sm_loc_remote "$SM_ARTISTS"; then
      fail "the mirror runs on the machine that holds the library, and here that is $SM_ARTISTS"
      return 1
    fi
  }

  sm_mirror_get() {
    jq -r --arg k "$1" '.[$k] // empty | tostring' "$SM_MIRROR_STATE" 2>/dev/null || true
  }

  # Merge fields into the state file: sm_mirror_put '{"lastRun": 1}'.
  sm_mirror_put() {
    local tmp
    ensure_json "$SM_MIRROR_STATE" '{}' 0644 || return 0
    tmp="$(mktemp "$SM_MIRROR_STATE.XXXXXX")"
    if jq --argjson add "$1" '. + $add' "$SM_MIRROR_STATE" > "$tmp" 2>/dev/null; then
      mv -f "$tmp" "$SM_MIRROR_STATE"
    else
      rm -f "$tmp"
    fi
  }

  # rsync's name for a location: host:path, or just the path.
  sm_mirror_rsync_dest() {
    if sm_loc_remote "$1"; then
      printf '%s:%s' "$(sm_loc_host "$1")" "$(sm_loc_path "$1")"
    else
      sm_loc_path "$1"
    fi
  }

  # rsync towards one location: secluded arguments (-s, so a name with a
  # space or a quote is not split again on the far side), names as they are
  # (-8: in a C locale, which is what a systemd unit has, rsync prints
  # "Şebnem" as "\#305\#236ebnem" and every name read back would be wrong),
  # and ssh with that location's port when it is remote.
  sm_mirror_rsync() {
    local loc="$1"
    shift
    if sm_loc_remote "$loc"; then
      sm_loc_ssh_cmd "$loc"
      rsync -s -8 -e "''${SM_LOC_SSH[*]}" "$@"
    else
      rsync -s -8 "$@"
    fi
  }

  # Why the phone should be left alone now, printed, and success; nothing and
  # failure when it may be used. Only a clear answer stops a run: a phone
  # whose files do not answer is not taken to be on mobile data. Android's own
  # files, which any user reads (no Termux:API): wlan0 is "up" while it is on
  # a Wi-Fi network, and its battery is "battery".
  sm_mirror_blocked() {
    [ "$SM_MIRROR_TERMUX" = 1 ] || return 1
    local raw wifi pct status
    if [ "$SM_MIRROR_WIFI_ONLY" = 1 ]; then
      raw="$(sm_loc_sh "$SM_MIRROR_TARGET" "timeout 20 cat /sys/class/net/wlan0/operstate" 2>/dev/null || true)"
      case "$raw" in
        up) wifi=yes ;;
        down | dormant | lowerlayerdown | notpresent) wifi=no ;;
        *) wifi="" ;;
      esac
      if [ "$wifi" = no ]; then
        printf '%s' "the phone is not on Wi-Fi"
        return 0
      fi
    fi
    if [ "$SM_MIRROR_MIN_BATTERY" -gt 0 ]; then
      raw="$(sm_loc_sh "$SM_MIRROR_TARGET" "timeout 20 cat /sys/class/power_supply/battery/capacity /sys/class/power_supply/battery/status" 2>/dev/null || true)"
      pct="$(sed -n 1p <<< "$raw")"
      status="$(sed -n 2p <<< "$raw" | tr '[:lower:]' '[:upper:]')"
      if [ "$status" = DISCHARGING ] && [ -n "$pct" ] \
         && [ "$pct" -lt "$SM_MIRROR_MIN_BATTERY" ] 2>/dev/null; then
        printf 'the phone battery is at %s%%' "$pct"
        return 0
      fi
    fi
    return 1
  }

  # A run that leaves the phone alone. Said every time, for the journal, but
  # logged only when the reason changes: a phone on mobile data all day would
  # otherwise fill the log with one line every quarter of an hour.
  sm_mirror_skip() {
    local why="$1"
    note "not copying now: $why"
    if [ "$(sm_mirror_get lastSkip)" != "$why" ]; then
      sm_music_log warn music-mirror "waiting: $why" "$SM_MIRROR_TARGET"
    fi
    sm_mirror_put "$(jq -n --arg why "$why" --argjson t "$(date +%s)" \
      '{ lastSkip: $why, lastLook: $t }')"
  }

  # The songs under a local folder, "<path>\t<size>", hidden files left out.
  sm_mirror_list() {
    ( cd "$1" && find . -type f ! -path '*/.*' -printf '%P\t%s\n' ) | LC_ALL=C sort
  }

  # What a run would do, as files in the work folder:
  #   send   "<size>\t<path>" for every song to copy
  #   extra  "<path>" for every song only the phone has
  # Two dry runs: one for what to send, with sizes, and one listing only what
  # --delete would remove (--existing with --ignore-existing sends nothing).
  # Hidden names are out of both, which keeps the phone's own files and the
  # incoming folder out of reach.
  sm_mirror_plan() {
    local work="$1" src="$2" dest="$3"
    sm_mirror_rsync "$SM_MIRROR_TARGET" -rt --modify-window=1 --exclude='.*' \
      --dry-run --out-format='%i %l %n' -- "$src/" "$dest/" \
      > "$work/plan.send" 2> "$work/plan.err" || return 1
    sed -n 's/^[<>]f[^ ]* \([0-9]*\) /\1\t/p' "$work/plan.send" > "$work/send"
    sm_mirror_rsync "$SM_MIRROR_TARGET" -r --exclude='.*' --dry-run --delete \
      --existing --ignore-existing --itemize-changes -- "$src/" "$dest/" \
      > "$work/plan.extra" 2>> "$work/plan.err" || return 1
    sed -n 's/^\*deleting  *//p' "$work/plan.extra" | { grep -v '/$' || true; } > "$work/extra"
  }

  # Send the songs in the work folder's "send" list, half a gigabyte at a time,
  # asking the phone before every part after the first whether it may still be
  # used. Fails when a part did; SM_MIRROR_STOPPED says why it stopped early.
  #
  # rsync's 23 and 24 (some files could not be sent, or vanished) do not stop
  # the run: one name the phone's card will not take must not hold back every
  # other song, at every run, forever. Their complaints are kept in
  # push.errors for the run to report.
  sm_mirror_push() {
    local work="$1" src="$2" dest="$3" part why first=1 counts rc
    rm -f "$work"/part.*
    : > "$work/push.errors"
    awk -F'\t' -v max="$((SM_MIRROR_PART_MB * 1024 * 1024))" -v dir="$work" '
      { if (sum > 0 && sum + $1 > max) { n++; sum = 0 }
        sum += $1
        sub(/^[^\t]*\t/, "")
        print > (dir "/part." sprintf("%05d", n)) }' "$work/send"
    for part in "$work"/part.*; do
      [ -e "$part" ] || continue
      if [ "$first" -eq 0 ] && why="$(sm_mirror_blocked)"; then
        SM_MIRROR_STOPPED="$why"
        note "stopped part way: $why"
        break
      fi
      first=0
      rc=0
      sm_mirror_rsync "$SM_MIRROR_TARGET" -t --modify-window=1 \
        --temp-dir="$SM_MIRROR_INCOMING" --out-format='%i %l %n' \
        --files-from="$part" -- "$src/" "$dest/" \
        > "$part.out" 2> "$work/push.err" || rc=$?
      counts="$(awk '$1 ~ /^[<>]f/ { n++; b += $2 } END { printf "%d %d", n, b }' "$part.out")"
      SM_MIRROR_SENT=$((SM_MIRROR_SENT + ''${counts% *}))
      SM_MIRROR_BYTES=$((SM_MIRROR_BYTES + ''${counts#* }))
      case "$rc" in
        0) ;;
        23|24) cat "$work/push.err" >> "$work/push.errors" ;;
        *) return 1 ;;
      esac
    done
  }

  # Delete the listed songs from the phone, then the folders left empty.
  # Prints how many went. The list goes over stdin, so its length is no
  # limit, and the far side refuses any path that could leave the folder.
  sm_mirror_delete() {
    local list="$1" root
    root="$(sm_loc_path "$SM_MIRROR_TARGET")"
    sm_loc_sh_in "$SM_MIRROR_TARGET" "cd $(sm_q "$root") || exit 1
      n=0
      while IFS= read -r f; do
        case \"\$f\" in \"\"|/*|../*|*/../*) continue ;; esac
        rm -f -- \"\$f\" && n=\$((n + 1))
      done
      find . -mindepth 1 -depth -type d -empty ! -path '*/.*' -delete 2>/dev/null
      printf '%s' \"\$n\"" < "$list" 2>/dev/null || printf '0'
  }

  # Byte-by-byte comparison of a slice of the songs, the longest unchecked
  # first, and a fresh copy of any the phone holds wrongly. $4 is how many
  # megabytes to read; 0 reads them all.
  sm_mirror_compare() {
    local work="$1" src="$2" dest="$3" mb="$4" now
    now="$(date +%s)"
    touch "$SM_MIRROR_CHECKED"
    sm_mirror_list "$src" > "$work/all"
    # FILENAME, not NR == FNR: the second is wrong when the first file is
    # empty, which it is on the very first run.
    awk -F'\t' '
      FILENAME == ARGV[1] { at[$1] = $2; next }
      { print (($1 in at) ? at[$1] : 0) "\t" $2 "\t" $1 }' \
      "$SM_MIRROR_CHECKED" "$work/all" \
      | LC_ALL=C sort -t "$(printf '\t')" -k1,1n \
      | awk -F'\t' -v max="$((mb * 1024 * 1024))" '
          max > 0 && sum >= max { exit }
          { sum += $2; sub(/^[^\t]*\t[^\t]*\t/, ""); print }' \
      > "$work/compare"
    [ -s "$work/compare" ] || return 0

    note "comparing $(wc -l < "$work/compare") song(s) byte by byte with the phone…"
    local rc=0
    sm_mirror_rsync "$SM_MIRROR_TARGET" -t -c --modify-window=1 \
      --temp-dir="$SM_MIRROR_INCOMING" --out-format='%i %l %n' \
      --files-from="$work/compare" -- "$src/" "$dest/" \
      > "$work/compare.out" 2> "$work/compare.err" || rc=$?
    case "$rc" in
      0) ;;
      23|24) cat "$work/compare.err" >> "$work/push.errors" ;;
      *) return 1 ;;
    esac
    SM_MIRROR_FIXED="$(awk '$1 ~ /^[<>]f/ { n++ } END { print n + 0 }' "$work/compare.out")"
    SM_MIRROR_COMPARED="$(wc -l < "$work/compare" | tr -d ' ')"

    # Every song of the slice compared now; songs no longer in the library
    # forgotten.
    awk -F'\t' -v now="$now" '
      FILENAME == ARGV[1] { done[$0] = 1; next }
      FILENAME == ARGV[2] { here[$1] = 1; next }
      ($1 in here) && !($1 in done) { print }
      END { for (f in done) print f "\t" now }' \
      "$work/compare" "$work/all" "$SM_MIRROR_CHECKED" > "$work/checked.new"
    mv -f "$work/checked.new" "$SM_MIRROR_CHECKED"
  }

  # The phone's playlists: copied here, dead entries pointed at where their
  # songs are now and written back (unless the phone changed the file in the
  # meantime), and the "(deezer) …" playlists sent the other way, with the
  # ones whose Deezer list is gone removed. $2 is 1 when the library changed
  # in this run.
  sm_mirror_playlists() {
    local work="$1" changed="''${2:-1}" ploc="$SM_MIRROR_PLAYLISTS" here="$SM_PLAYLISTS"
    local pdest prefix name size mtime now_size result fixed dead stamp
    [ -n "$ploc" ] && [ -n "$here" ] || return 0
    pdest="$(sm_mirror_rsync_dest "$ploc")"
    pdest="''${pdest%/}"
    mkdir -p "$here"

    # The phone's own, as they are now: name, size, time.
    if ! sm_loc_sh "$ploc" "cd $(sm_q "$(sm_loc_path "$ploc")") && find . -maxdepth 1 -type f -name '*.m3u' ! -name '(deezer) *' -printf '%f\t%s\t%T@\n'" \
         > "$work/pl.list" 2>/dev/null; then
      warn "could not read the phone's playlists"
      return 1
    fi
    sm_mirror_rsync "$ploc" -rt --modify-window=1 --exclude='.*' --exclude='(deezer) *' \
      --include='*.m3u' --exclude='*' --out-format='%n' -- "$pdest/" "$here/" \
      > "$work/pl.pulled" 2>/dev/null \
      || { warn "could not copy the phone's playlists"; return 1; }

    sm_mirror_rsync "$ploc" -rt --modify-window=1 --delete \
      --include='(deezer) *.m3u' --exclude='*' -- "$here/" "$pdest/" 2>/dev/null \
      || warn "could not send the Deezer playlists"

    # An entry only goes dead when a song or a playlist moves: the library
    # changed in this run, or the phone changed a playlist. With neither, the
    # last count of dead entries still holds, and reading every playlist
    # against the whole library every quarter hour would be work for nothing.
    if [ "$changed" -eq 0 ] && ! grep -q '\.m3u$' "$work/pl.pulled"; then
      SM_MIRROR_PL_DEAD="$(sm_mirror_get playlistDead)"
      [ -n "$SM_MIRROR_PL_DEAD" ] || SM_MIRROR_PL_DEAD=0
      return 0
    fi

    # Pointing entries at songs needs the library as it is after this run.
    sm_music_index_build >/dev/null 2>&1 || return 0
    prefix="''${SM_ARTISTS%/}"
    prefix="''${prefix##*/}"
    stamp="$(date +%Y-%m-%d_%H%M%S)"

    while IFS=$'\t' read -r name size mtime; do
      [ -n "$name" ] && [ -f "$here/$name" ] || continue
      result="$(jq -R -s --slurpfile ix "$SM_INDEX" --arg prefix "$prefix" \
                  -f "$SM_JQ_PLAYLIST_FIX" "$here/$name" 2>/dev/null)" || continue
      fixed="$(jq -r '.fixed' <<< "$result")"
      dead="$(jq -r '.dead' <<< "$result")"
      SM_MIRROR_PL_DEAD=$((SM_MIRROR_PL_DEAD + dead))
      [ "$fixed" -gt 0 ] || continue
      # Written back only if the phone still holds what was read: a playlist
      # edited on the phone a moment ago is left for the next run.
      now_size="$(sm_loc_sh "$ploc" "stat -c '%s %Y' $(sm_q "$(sm_loc_path "$ploc")/$name")" 2>/dev/null || true)"
      if [ "$now_size" != "$size ''${mtime%.*}" ]; then
        continue
      fi
      ensure_dir "$SM_STATE_DIR/playlist-backups/$stamp" 0755
      cp -p -- "$here/$name" "$SM_STATE_DIR/playlist-backups/$stamp/$name"
      jq -j '.text' <<< "$result" > "$here/$name.new" && mv -f "$here/$name.new" "$here/$name"
      if sm_mirror_rsync "$ploc" -t -- "$here/$name" "$pdest/" 2>/dev/null; then
        SM_MIRROR_PL_FIXED=$((SM_MIRROR_PL_FIXED + fixed))
        note "  $name: $fixed entr(ies) pointed at where the song is now"
        sm_music_log success music-playlist "$name: $fixed entries fixed" "$ploc"
      fi
    done < "$work/pl.list"
  }

  # Tell the phone's MPD to look for new and changed songs, or they stay
  # invisible to it until something else does.
  sm_mirror_mpd_update() {
    [ -n "$SM_MIRROR_MPD_HOST" ] || return 0
    local SM_MPD_HOST="$SM_MIRROR_MPD_HOST" SM_MPD_PORT="$SM_MIRROR_MPD_PORT"
    local SM_MPD_PASSWORD="$SM_MIRROR_MPD_PASSWORD"
    if sm_mpd_cmd "update" >/dev/null 2>&1; then
      note "the phone's MPD is reading the new songs"
    fi
  }

  cmd_mirror_run() {
    local first=0 dry=0 as_json=0 delete_extra=0 compare_all=0 told=0
    local max_delete="$SM_MIRROR_MAX_DELETE"

    while [ "$#" -gt 0 ]; do
      case "$1" in
        --first) first=1; shift ;;
        --dry-run) dry=1; shift ;;
        --json) as_json=1; shift ;;
        --delete-extra) delete_extra=1; shift ;;
        --check-all) compare_all=1; shift ;;
        --max-delete)
          if [ -z "''${2:-}" ]; then fail "--max-delete needs a number"; return 1; fi
          max_delete="$2"; told=1; shift 2 ;;
        *) fail "unknown option: $1"; return 1 ;;
      esac
    done

    sm_music_ready || return 1
    sm_mirror_ready || return 1

    ensure_dir "$SM_STATE_DIR" 0755
    exec 8>"$SM_STATE_DIR/music-mirror.lock"
    if ! flock -n 8; then
      note "a mirror run is already going; leaving it to that one"
      return 0
    fi

    if [ "$(sm_mirror_get started)" != true ] && [ "$first" -eq 0 ] && [ "$dry" -eq 0 ]; then
      note "the mirror has not started yet: the library is checked and tidied once, then the phone is made to match it"
      note "run scripts/setup-music-repair.sh from the Matrix repository (or: sm music mirror run --first)"
      return 0
    fi

    local src dest work why
    src="$(sm_loc_path "$SM_ARTISTS")"
    src="''${src%/}"
    dest="$(sm_mirror_rsync_dest "$SM_MIRROR_TARGET")"
    dest="''${dest%/}"

    # An empty library folder is a disk that is not there, not a library that
    # was emptied, and must never be mirrored onto the phone.
    if [ ! -d "$src" ] || [ -z "$(ls -A "$src" 2>/dev/null)" ]; then
      fail "the library is missing or empty ($src); the phone is left alone"
      sm_music_log fail music-mirror "library missing or empty" "$src"
      return 1
    fi

    if ! sm_loc_ok "$SM_MIRROR_TARGET"; then
      if [ "$dry" -eq 1 ]; then fail "the phone cannot be reached"; return 1; fi
      sm_mirror_skip "the phone cannot be reached, or its music folder is missing"
      return 0
    fi
    if [ "$dry" -eq 0 ] && why="$(sm_mirror_blocked)"; then
      sm_mirror_skip "$why"
      return 0
    fi

    work="$(mktemp -d)"
    : > "$work/push.errors"
    if [ "$dry" -eq 0 ]; then
      sm_loc_sh "$SM_MIRROR_TARGET" "d=$(sm_q "$(sm_loc_path "$SM_MIRROR_TARGET")/$SM_MIRROR_INCOMING"); mkdir -p \"\$d\" && find \"\$d\" -mindepth 1 -delete" \
        >/dev/null 2>&1 || true
    fi

    if ! sm_mirror_plan "$work" "$src" "$dest"; then
      fail "could not compare the library with the phone"
      tail -n 5 "$work/plan.err" | while IFS= read -r why; do note "  $why"; done
      sm_music_log fail music-mirror "compare failed" "$SM_MIRROR_TARGET"
      rm -rf "$work"
      return 1
    fi

    # Songs only the phone has: dropped from the library since the last run
    # (deleted here too), or new on the phone (adopted). A first run has no
    # last run to go by, and keeps them unless told to delete.
    : > "$work/delete"
    : > "$work/adopt"
    if [ -s "$work/extra" ]; then
      if [ "$first" -eq 1 ] && [ "$delete_extra" -eq 1 ]; then
        cp "$work/extra" "$work/delete"
      elif [ -s "$SM_MIRROR_FILES" ]; then
        awk -v del="$work/delete" -v adopt="$work/adopt" '
          FILENAME == ARGV[1] { known[$0] = 1; next }
          { if ($0 in known) print > del; else print > adopt }' \
          "$SM_MIRROR_FILES" "$work/extra"
      else
        cp "$work/extra" "$work/adopt"
      fi
    fi

    local n_send send_mb n_del n_adopt n_here n_known refused=""
    n_send="$(wc -l < "$work/send" | tr -d ' ')"
    send_mb="$(awk -F'\t' '{ b += $1 } END { printf "%d", b / 1048576 }' "$work/send")"
    n_del="$(wc -l < "$work/delete" | tr -d ' ')"
    n_adopt="$(wc -l < "$work/adopt" | tr -d ' ')"
    n_here="$(sm_mirror_list "$src" | wc -l | tr -d ' ')"
    n_known=0
    [ ! -s "$SM_MIRROR_FILES" ] || n_known="$(wc -l < "$SM_MIRROR_FILES" | tr -d ' ')"

    # Deleting is held to a limit, and refused outright when the library has
    # shrunk to under half of what it was: that is a disk or a mistake, not a
    # week of tidying. A limit given by hand (--max-delete) is someone who has
    # looked, and lifts both.
    if [ "$told" -eq 0 ] && [ "$n_del" -gt 0 ] && [ "$n_known" -gt 0 ] \
       && [ $((n_here * 2)) -lt "$n_known" ]; then
      refused="the library holds $n_here songs where it held $n_known"
    elif [ "$n_del" -gt "$max_delete" ]; then
      refused="$n_del songs would go, more than the $max_delete one run may delete"
    fi

    if [ "$dry" -eq 1 ]; then
      if [ "$as_json" -eq 1 ]; then
        jq -n --argjson send "$n_send" --argjson mb "$send_mb" --argjson delete "$n_del" \
              --argjson adopt "$n_adopt" --argjson extra "$(wc -l < "$work/extra" | tr -d ' ')" \
              --arg refused "$refused" \
              '{ send: $send, sendMB: $mb, delete: $delete, adopt: $adopt, extra: $extra, refused: $refused }'
      else
        printf '%s song(s) to copy to the phone (%s MB)\n' "$n_send" "$send_mb"
        printf '%s song(s) on the phone the library no longer has, to delete there\n' "$n_del"
        printf '%s song(s) only on the phone, to copy into the library\n' "$n_adopt"
        [ -z "$refused" ] || warn "nothing would be deleted: $refused"
      fi
      rm -rf "$work"
      return 0
    fi

    if [ -n "$refused" ]; then
      warn "not deleting anything from the phone: $refused"
      note "look at the library, then: sm music mirror run --max-delete $n_del"
      sm_music_log fail music-mirror "deletions refused: $refused" "$SM_MIRROR_TARGET"
      # Kept as known, so the next run still sees them as dropped from the
      # library rather than adopting them back into it.
      cp "$work/delete" "$work/held"
      : > "$work/delete"
    fi

    SM_MIRROR_SENT=0; SM_MIRROR_BYTES=0; SM_MIRROR_STOPPED=""
    if [ "$n_send" -gt 0 ]; then
      note "copying $n_send song(s), $send_mb MB, to the phone…"
      if ! sm_mirror_push "$work" "$src" "$dest"; then
        fail "copying to the phone failed after $SM_MIRROR_SENT song(s)"
        tail -n 5 "$work/push.err" | while IFS= read -r why; do note "  $why"; done
        sm_music_log fail music-mirror "copy failed after $SM_MIRROR_SENT song(s)" "$SM_MIRROR_TARGET"
        rm -rf "$work"
        return 1
      fi
    fi

    local deleted=0 adopted=0
    if [ -s "$work/delete" ]; then
      deleted="$(sm_mirror_delete "$work/delete")"
      [ -n "$deleted" ] || deleted=0
    fi
    if [ -s "$work/adopt" ]; then
      if sm_mirror_rsync "$SM_MIRROR_TARGET" -t --modify-window=1 --ignore-existing \
           --out-format='%i %n' --files-from="$work/adopt" -- "$dest/" "$src/" \
           > "$work/adopt.out" 2>/dev/null; then
        adopted="$(awk '$1 ~ /^>f/ { n++ } END { print n + 0 }' "$work/adopt.out")"
      else
        warn "could not copy the phone's new songs into the library"
      fi
    fi

    SM_MIRROR_PL_FIXED=0; SM_MIRROR_PL_DEAD=0
    local changed=0
    if [ $((SM_MIRROR_SENT + deleted + adopted)) -gt 0 ] || [ "$first" -eq 1 ] \
       || [ -z "$(sm_mirror_get playlistDead)" ]; then
      changed=1
    fi
    sm_mirror_playlists "$work" "$changed" || true

    # The byte-by-byte comparison: a slice every few hours, or all of it when
    # asked. Not after a copy that stopped part way: the phone said no.
    SM_MIRROR_FIXED=0; SM_MIRROR_COMPARED=0
    local now last
    now="$(date +%s)"
    last="$(sm_mirror_get lastCompare)"
    if [ -z "$SM_MIRROR_STOPPED" ] \
       && { [ "$compare_all" -eq 1 ] || [ $((now - ''${last:-0})) -ge "$SM_MIRROR_VERIFY_EVERY" ]; }; then
      if why="$(sm_mirror_blocked)"; then
        note "no comparison now: $why"
      elif [ "$compare_all" -eq 1 ]; then
        sm_mirror_compare "$work" "$src" "$dest" 0 || warn "the comparison with the phone failed"
        sm_mirror_put "{\"lastCompare\": $now}"
      elif [ "$SM_MIRROR_VERIFY_MB" -gt 0 ]; then
        sm_mirror_compare "$work" "$src" "$dest" "$SM_MIRROR_VERIFY_MB" || warn "the comparison with the phone failed"
        sm_mirror_put "{\"lastCompare\": $now}"
      fi
    fi

    if [ $((SM_MIRROR_SENT + deleted + SM_MIRROR_FIXED)) -gt 0 ]; then
      sm_mirror_mpd_update
    fi

    # What the phone now matches: the library, plus anything whose deletion
    # was refused (see above).
    { sm_mirror_list "$src" | cut -f1; [ ! -s "$work/held" ] || cat "$work/held"; } \
      | LC_ALL=C sort -u > "$SM_MIRROR_FILES.new"
    mv -f "$SM_MIRROR_FILES.new" "$SM_MIRROR_FILES"

    local summary
    summary="copied $SM_MIRROR_SENT ($(human_bytes "$SM_MIRROR_BYTES")), deleted $deleted, took in $adopted"
    [ "$SM_MIRROR_COMPARED" -eq 0 ] || summary="$summary, compared $SM_MIRROR_COMPARED byte by byte ($SM_MIRROR_FIXED sent again)"
    [ "$SM_MIRROR_PL_FIXED" -eq 0 ] || summary="$summary, $SM_MIRROR_PL_FIXED playlist entries fixed"
    [ -z "$SM_MIRROR_STOPPED" ] || summary="$summary; stopped early: $SM_MIRROR_STOPPED"

    if [ -s "$work/push.errors" ]; then
      warn "some songs could not be copied to the phone:"
      grep -v '^rsync error' "$work/push.errors" | head -n 5 | while IFS= read -r why; do note "  $why"; done
      sm_music_log fail music-mirror "some songs could not be copied: $(grep -v '^rsync error' "$work/push.errors" | head -n 1)" "$SM_MIRROR_TARGET"
    fi

    sm_mirror_put "$(jq -n --arg s "$summary" --argjson t "$now" --argjson dead "$SM_MIRROR_PL_DEAD" \
      '{ started: true, lastRun: $t, lastLook: $t, lastSkip: "", lastSummary: $s, playlistDead: $dead }')"

    if [ $((SM_MIRROR_SENT + deleted + adopted + SM_MIRROR_FIXED + SM_MIRROR_PL_FIXED)) -gt 0 ] || [ "$first" -eq 1 ]; then
      printf '%s✓%s %s\n' "$C_SUCCESS" "$C_RESET" "$summary"
      sm_music_log success music-mirror "$summary" "$SM_MIRROR_TARGET"
    elif [ -z "$refused" ] && [ ! -s "$work/push.errors" ]; then
      note "the phone already matches the library"
    fi
    rm -rf "$work"
  }

  cmd_mirror_status() {
    sm_mirror_ready || return 1
    local reach why plan last skip compared total dead started now

    table_begin "music mirror"
    table_columns setting value state
    table_align l l l
    table_row "library" "$SM_ARTISTS" ""

    if sm_loc_ok "$SM_MIRROR_TARGET"; then
      reach=1
      table_row "phone" "$SM_MIRROR_TARGET" "$(cell success "reachable")"
      if why="$(sm_mirror_blocked)"; then
        table_row "now" "$why" "$(cell warning "waiting")"
      fi
    else
      reach=0
      table_row "phone" "$SM_MIRROR_TARGET" "$(cell error "unreachable")"
    fi

    started="$(sm_mirror_get started)"
    if [ "$started" = true ]; then
      table_row "started" "yes" "$(cell success "running")"
    else
      table_row "started" "not yet" "$(cell warning "run scripts/setup-music-repair.sh")"
    fi

    last="$(sm_mirror_get lastRun)"
    if [ -n "$last" ]; then
      table_row "last copy" "$(relative_time "@$last") — $(sm_mirror_get lastSummary)" ""
    fi
    skip="$(sm_mirror_get lastSkip)"
    [ -z "$skip" ] || table_row "last look" "$(relative_time "@$(sm_mirror_get lastLook)") — $skip" "$(cell warning "waiting")"

    # A dry run says what the next run would do. A run going at this moment
    # holds the lock and the dry run says nothing, which leaves these out.
    if [ "$reach" -eq 1 ] \
       && plan="$(cmd_mirror_run --dry-run --json 2>/dev/null)" \
       && jq -e .send <<< "$plan" >/dev/null 2>&1; then
      table_row "to copy" "$(jq -r '"\(.send) song(s), \(.sendMB) MB"' <<< "$plan")" ""
      table_row "only on the phone" "$(jq -r '"\(.extra): \(.delete) to delete, \(.adopt) to take in"' <<< "$plan")" ""
    fi

    if [ -s "$SM_MIRROR_CHECKED" ]; then
      now="$(date +%s)"
      compared="$(awk -F'\t' -v since="$((now - 7 * 86400))" '$2 >= since { n++ } END { print n + 0 }' "$SM_MIRROR_CHECKED")"
      total="$(sm_mirror_list "$(sm_loc_path "$SM_ARTISTS")" | wc -l | tr -d ' ')"
      table_row "compared" "$compared of $total song(s) byte by byte in the last 7 days" ""
    fi
    dead="$(sm_mirror_get playlistDead)"
    [ -z "$dead" ] || [ "$dead" = 0 ] || table_row "playlists" "$dead entr(ies) point at songs that are nowhere" "$(cell warning "dead")"
    table_end
  }

  cmd_music_mirror() {
    case "''${1:-}" in
      ""|status) [ "$#" -eq 0 ] || shift; cmd_mirror_status "$@" ;;
      run) shift; cmd_mirror_run "$@" ;;
      check) shift; cmd_mirror_run --check-all "$@" ;;
      -h|--help) help_output music mirror ;;
      *)
        fail "unknown mirror command: $1"
        note "status, run, check"
        return 1
        ;;
    esac
  }
''
