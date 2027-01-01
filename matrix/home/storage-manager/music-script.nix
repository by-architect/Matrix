# music-script — the `sm music` commands: search, install, index, pull,
# status and health. Finds music on Deezer (first) or YouTube and files each
# track under the first artist named, never in an "A;B" folder.
# Returns bash functions; default.nix adds them to `sm` (extraLibs).
{ ... }:

''

  # --- the index --------------------------------------------------------------
  #
  # A local JSON snapshot of the library: artist, album, title, duration and
  # the normalized keys the duplicate check compares on.
  #
  # It exists because the useful answer — "I already own this song, under a
  # different filename" — needs the whole library on hand at once, and the
  # library is thousands of files on a machine at the end of a Tailscale link.
  # One read per rebuild, none per search.

  # Seconds since the index was built, or -1 when there isn't one.
  sm_music_index_age() {
    local built now then_
    if [ ! -s "$SM_INDEX" ] || [ "$SM_STATE_DIR/music-published" -nt "$SM_INDEX" ]; then
      printf '%s' "-1"
      return 0
    fi
    built="$(jq -r '.built // empty' "$SM_INDEX" 2>/dev/null || true)"
    if [ -z "$built" ]; then printf '%s' "-1"; return 0; fi
    now="$(date +%s)"
    then_="$(date -d "$built" +%s 2>/dev/null || echo 0)"
    if [ "$then_" -eq 0 ]; then printf '%s' "-1"; return 0; fi
    printf '%s' "$((now - then_))"
  }

  sm_music_index_source() {
    jq -r '.source // "none"' "$SM_INDEX" 2>/dev/null || printf 'none'
  }

  # MPD first, because it has already parsed every tag in the collection: the
  # artist and title come from the file rather than from its name, and a file
  # MPD could not decode is flagged for free.
  sm_music_index_from_mpd() {
    local songs prefix built
    sm_mpd_ok || return 1

    songs="$(sm_mpd_songs)"
    [ -n "$songs" ] || return 1

    prefix="$(sm_mpd_prefix "$songs")"
    if ! built="$(printf '%s\n' "$songs" | jq -R -s 'split("\n")' \
                  | jq --arg now "$(date -Iseconds)" \
                       --arg strip "$prefix" \
                       --arg loc "$SM_ARTISTS" \
                       -f "$SM_JQ_MPD_INDEX")"; then
      return 1
    fi
    printf '%s\n' "$built" > "$SM_INDEX"
  }

  # The fallback: walk the tree over SSH and read the paths.
  sm_music_index_from_scan() {
    local tmp loc root out read_any=0 built
    tmp="$(mktemp)"
    for loc in "''${SM_LIBRARIES[@]}"; do
      [ -n "$loc" ] || continue
      root="$(sm_loc_path "$loc")"
      # -printf '%P' gives the path relative to the root, which is exactly the
      # Artist/Album/Track shape the jq parser expects; the size and time
      # ride along for free (see the index program).
      if ! out="$(sm_loc_sh "$loc" \
            "find $(sm_q "$root") -type f \\( $SM_FIND_EXPR \\) -printf '%P\t%s\t%T@\n'" 2>/dev/null)"; then
        warn "library unreadable, skipped: $loc"
        continue
      fi
      read_any=1
      printf '%s\n' "$out" \
        | awk -v loc="$loc" -v root="$root" 'NF { print loc "\t" root "\t" $0 }' >> "$tmp"
    done

    if [ "$read_any" -eq 0 ]; then
      rm -f "$tmp"
      return 1
    fi

    if ! built="$(jq -R -s 'split("\n")' < "$tmp" \
                  | jq --arg now "$(date -Iseconds)" -f "$SM_JQ_INDEX")"; then
      rm -f "$tmp"
      return 1
    fi
    rm -f "$tmp"
    printf '%s\n' "$built" > "$SM_INDEX"
  }

  sm_music_index_build() {
    ensure_dir "''${SM_INDEX%/*}" 0755

    if sm_mpd_enabled; then
      if sm_music_index_from_mpd; then return 0; fi
      warn "MPD at $SM_MPD_HOST:$SM_MPD_PORT did not answer — reading the filesystem instead"
    fi

    if sm_music_index_from_scan; then return 0; fi

    fail "no library could be read — check sm music status"
    return 1
  }

  # Build the index if there is none, or if it has aged out. `force` rebuilds
  # regardless. A failed rebuild is not fatal to a search: an empty index makes
  # every result read "new", which is wrong but still lets you download, and
  # the warning says why.
  sm_music_index_ensure() {
    local force="''${1:-0}" age
    age="$(sm_music_index_age)"
    if [ "$force" = "1" ] || [ "$age" -lt 0 ] || [ "$age" -gt "$SM_INDEX_MAX_AGE" ]; then
      note "reading the music library…"
      sm_music_index_build || warn "carrying on without a library index"
    fi
    if [ ! -s "$SM_INDEX" ]; then
      ensure_dir "''${SM_INDEX%/*}" 0755
      printf '%s\n' '{"built":"","source":"none","count":0,"tracks":[],"by_key":{},"by_title":{},"artist_dirs":[]}' > "$SM_INDEX"
    fi
  }

  cmd_music_index() {
    sm_music_ready || return 1
    sm_music_index_build || return 1
    printf '%s%s%s tracks indexed %s(from %s)%s\n' \
      "$C_SUCCESS" "$(jq -r '.count' "$SM_INDEX")" "$C_RESET" \
      "$C_DIM" "$(sm_music_index_source)" "$C_RESET"
  }

  # After anything is written into the tree, MPD has to be told or the next
  # search will still say the track is missing.
  #
  # `update` and not `rescan`: update re-reads what has changed by timestamp,
  # which is exactly a newly written file, while rescan re-reads the entire
  # collection and on a phone that is minutes of work for one track. Scoped to
  # the directory that changed, for the same reason.
  sm_music_mpd_update() {
    local sub="''${1:-}" uri prefix
    sm_mpd_ok || return 0
    # The configured prefix if there is one, otherwise whatever the last index
    # read worked out — MPD names directories relative to its music_directory,
    # and an update aimed anywhere else is accepted and ignored.
    prefix="$SM_MPD_STRIP"
    [ -n "$prefix" ] || prefix="$(jq -r '.prefix // ""' "$SM_INDEX" 2>/dev/null || printf "")"
    uri="''${prefix:+$prefix/}$sub"
    uri="''${uri%/}"
    sm_mpd_cmd "update \"$(printf '%s' "$uri" | sed 's/"/\\"/g')\"" >/dev/null 2>&1 || true
    # Wait for the update to finish, so the index rebuilt straight after sees
    # it. Bounded: a stuck update must not wedge the command that asked.
    # The answer is read whole before it is searched: `| grep -q` under
    # pipefail fails whenever grep finds the line before the reply ends, and
    # that would stop the wait while the update is still running.
    local waited=0 mpd_status
    while [ "$waited" -lt "$SM_MPD_TIMEOUT" ]; do
      mpd_status="$(sm_mpd_cmd "status" 2>/dev/null || true)"
      grep -q '^updating_db:' <<< "$mpd_status" || break
      sleep 1
      waited=$((waited + 1))
    done
  }

  # --- placement --------------------------------------------------------------
  #
  # Where a downloaded file goes. This is the rule the whole module was asked
  # for: a track credited to several artists belongs under the *first* one, not
  # in a new "A;B" directory beside them.
  #
  # The artist is read from the file's own tags rather than from the search
  # result, so an album download files each track correctly. The row is the
  # fallback for a file that arrived untagged.

  # Directory listings are cached for the length of one run: an album is
  # fifteen tracks going to one artist, and that should be one ssh round trip,
  # not fifteen. These fill the cache rather than printing it — a
  # `sm_music_dirs | sm_pick_dir` pipeline would run the assignment in a
  # subshell, where the cache it just filled dies with the pipeline.
  declare -A SM_DIR_CACHE=()

  sm_music_load_dirs() {
    local artist="''${1:-}" slot
    slot="''${artist:-__artists__}"
    if [ -z "''${SM_DIR_CACHE[$slot]:-}" ]; then
      if [ -z "$artist" ]; then
        SM_DIR_CACHE[$slot]="$(sm_loc_dirs "$SM_ARTISTS")"
      else
        SM_DIR_CACHE[$slot]="$(sm_loc_dirs "$SM_ARTISTS" "$artist")"
      fi
      # A bare newline marks "asked, got nothing", so an artist with nothing
      # installed yet is not asked about again.
      [ -n "''${SM_DIR_CACHE[$slot]}" ] || SM_DIR_CACHE[$slot]=$'\n'
    fi
  }

  # The tags of one audio file, as {artist, albumartist, album, title}.
  sm_music_tags() {
    ffprobe -v quiet -print_format json -show_format -show_streams -- "$1" 2>/dev/null \
      | jq -c -f "$SM_JQ_TAGS" 2>/dev/null || printf '%s' '{}'
  }

  # Move one downloaded file into place, leaving the destination directory —
  # relative to the artists root — in SM_PLACED_AT.
  #
  # A global rather than a value on stdout, because the caller would have to
  # read that through a command substitution, and a command substitution is a
  # subshell: the directory cache this fills would die with it.
  SM_PLACED_AT=""
  SM_PLACED_REL=""

  sm_music_place() {
    local file="$1" fb_artist="$2" fb_album="$3"
    local tags artist album first artist_dir album_dir

    tags="$(sm_music_tags "$file")"
    artist="$(jq -r '.artist // ""' <<< "$tags")"
    album="$(jq -r '.album // ""' <<< "$tags")"
    [ -n "$artist" ] || artist="$fb_artist"
    [ -n "$album" ] || album="$fb_album"
    # A track with no album anywhere is a single; deemix files those under the
    # track name, and so does the existing library.
    [ -n "$album" ] || album="$(jq -r '.title // ""' <<< "$tags")"
    [ -n "$album" ] || album="Singles"

    first="$(printf '%s' "$artist" | jq -R -r -f "$SM_JQ_FIRST")"
    [ -n "$first" ] || first="$artist"

    sm_music_load_dirs
    artist_dir="$(printf '%s\n' "''${SM_DIR_CACHE[__artists__]}" | sm_pick_dir "$first")"
    sm_music_load_dirs "$artist_dir"
    album_dir="$(printf '%s\n' "''${SM_DIR_CACHE[$artist_dir]}" | sm_pick_dir "$album")"

    sm_loc_mkdir "$SM_ARTISTS" "$artist_dir/$album_dir" || true
    if ! sm_loc_put "$file" "$SM_ARTISTS" "$artist_dir/$album_dir"; then
      return 1
    fi
    # Those directories are real now, so the cached listings that say otherwise
    # are dropped rather than left to make the next track create a duplicate.
    unset 'SM_DIR_CACHE[__artists__]'
    unset "SM_DIR_CACHE[$artist_dir]"
    SM_PLACED_AT="$artist_dir/$album_dir"
    SM_PLACED_REL="$artist_dir/$album_dir/''${file##*/}"
  }

  # --- downloading ------------------------------------------------------------

  sm_music_log() {
    local status="$1" command="$2" name="$3" target="$4" why="''${5:-}"
    log_output --journal --tag matrix-storage-manager \
      --service storage-manager --command "$command" --status "$status" \
      --name "$name" --target "$target" --log "$why"
  }

  # Why a fetch failed, in one line, out of its log: deemix's last
  # "<track> :: <message>" that is not a progress step, else the last line
  # that is not deemix's closing chatter. A failed install's record carries
  # this, so `matrix log` says why and not only that it failed.
  sm_fetch_reason() {
    local log="$1" line
    line="$(grep -E ' :: ' "$log" 2>/dev/null \
      | grep -vE ' :: (Getting|Tags got|Downloading|Applying|Tagging)' | tail -n 1 || true)"
    line="''${line##* :: }"
    [ -n "$line" ] || line="$(grep -vE '^[[:space:]]*$|All done!|Finished downloading|Download at [0-9]+%' \
      "$log" 2>/dev/null | tail -n 1 || true)"
    printf '%s' "$line"
  }

  # deemix asks for a new ARL on stdin when Deezer turns its own down, and
  # the /dev/null it reads from ends that with "Aborted!", which was all an
  # install said about it. The log is rewritten to say what happened and
  # what fixes it; failure when the log is about something else.
  SM_ARL_REFUSED=0
  sm_deemix_refused() {
    local log="$1"
    grep -q "Paste here your arl" "$log" 2>/dev/null || return 1
    SM_ARL_REFUSED=1
    printf '%s\n' \
      "Deezer refused the login: the ARL has expired" \
      "run matrix vault create-key deezer and rebuild this machine" > "$log"
  }

  # Fetch one normalized row into `work`, whichever source it came from.
  # Prints nothing; leaves the files in `work`.
  sm_music_fetch() {
    local row="$1" work="$2" log="$3"
    local src link artist title album file

    src="$(jq -r '.src' <<< "$row")"
    link="$(jq -r '.link' <<< "$row")"

    case "$src" in
      deezer)
        # Without an ARL deemix asks for one on stdin and waits. Inside a loop
        # over an album that is a hang with no explanation, so it is caught
        # here, and the call reads from /dev/null so no future prompt can block
        # either.
        if [ ! -s "$SM_DEEMIX_DIR/.arl" ]; then
          fail "no Deezer ARL at $SM_DEEMIX_DIR/.arl"
          note "Check key-deezer with matrix vault key list deezer, then rebuild this machine."
          return 1
        fi
        # Once Deezer has turned the ARL down, it turns down every other song
        # of this run the same way, so they are not asked about again.
        if [ "$SM_ARL_REFUSED" = 1 ]; then
          printf '%s\n' "not tried: Deezer refused the login (ARL) earlier in this run" > "$log"
          return 1
        fi
        if ! DEEMIX_DATA_DIR="$SM_DEEMIX_DIR" \
             deemix -b "$SM_BITRATE" -p "$work" "$link" > "$log" 2>&1 < /dev/null; then
          sm_deemix_refused "$log" || true
          return 1
        fi
        ;;
      youtube)
        artist="$(jq -r '.artist' <<< "$row")"
        title="$(jq -r '.title' <<< "$row")"
        album="$(jq -r 'if .album == "" then .title else .album end' <<< "$row")"
        file="$(sm_yt_fetch "$link" "$work" "$log")" || return 1
        [ -n "$file" ] || return 1
        # YouTube ships no usable metadata, so the tags are written from the
        # row — the same split the library match was made against.
        sm_yt_tag "$file" "$artist" "$title" "$album" "$link" || true
        # yt-dlp names the file after the video id, which is unambiguous and
        # unreadable. The library is named "%artist% - %title%" throughout, and
        # a file that does not follow that is one the filesystem scan — the
        # fallback reader — would parse wrongly.
        sm_yt_rename "$file" "$artist" "$title"
        ;;
      *)
        fail "unknown source: $src"
        return 1
        ;;
    esac
  }

  # The gateway validates and tags the audio before publishing it. Keep its
  # staging area out of the index, mirror and playlist update paths.
  cmd_music_fetch() {
    local src="''${1:-}" id="''${2:-}" work="''${3:-}" row
    if [ "$#" -ne 3 ] || [[ "$work" != /* ]] || [ ! -d "$work" ] || [ -L "$work" ] \
       || [ -n "$(find "$work" -mindepth 1 -print -quit)" ]; then
      fail "sm music fetch needs a source, track id and empty absolute directory"
      return 1
    fi
    case "$src" in
      deezer)
        [[ "$id" =~ ^[0-9]{1,16}$ ]] || return 1
        sm_music_lock
        row="$(jq -cn --arg id "$id" '{src:"deezer",link:("https://www.deezer.com/track/" + $id)}')"
        sm_music_fetch "$row" "$work" "$work/.fetch.log"
        ;;
      youtube)
        [[ "$id" =~ ^[a-zA-Z0-9_-]{11}$ ]] || return 1
        sm_music_lock
        sm_yt_fetch "https://www.youtube.com/watch?v=$id" "$work" "$work/.fetch.log" >/dev/null
        ;;
      *) fail "Expected deezer or youtube"; return 1 ;;
    esac
  }

  # One normalized row -> a downloaded, tagged, filed track.
  sm_music_install_row() {
    local row="$1" replace="''${2:-0}"
    local src link title artist album state work log files f dest whined placed=0

    row="$1"
    src="$(jq -r '.src // "deezer"' <<< "$row")"
    link="$(jq -r '.link // ""' <<< "$row")"
    title="$(jq -r '.title // ""' <<< "$row")"
    artist="$(jq -r '.artist // ""' <<< "$row")"
    album="$(jq -r '.album // ""' <<< "$row")"
    state="$(jq -r '.state // "new"' <<< "$row")"

    if [ -z "$link" ]; then
      fail "no link on that result"
      return 1
    fi

    printf '%s→%s %s%s%s — %s %s[%s]%s\n' \
      "$C_ACCENT" "$C_RESET" "$C_BOLD" "$artist" "$C_RESET" "$title" \
      "$C_DIM" "$src" "$C_RESET"

    ensure_dir "$SM_STAGING" 0755
    work="$(mktemp -d "$SM_STAGING/sm-XXXXXXXX")"
    log="$work/.fetch.log"

    if ! sm_music_fetch "$row" "$work" "$log"; then
      fail "  download failed"
      [ -s "$log" ] && tail -n 4 "$log" | while IFS= read -r whined; do note "    $whined"; done
      sm_music_log fail music-install "$artist — $title" "" "download failed: $(sm_fetch_reason "$log")"
      rm -rf "$work"
      return 1
    fi

    mapfile -t files < <(find "$work" -type f \( "''${SM_FIND_ARGS[@]}" \) 2>/dev/null || true)
    if [ "''${#files[@]}" -eq 0 ]; then
      fail "  nothing playable came down"
      [ -s "$log" ] && tail -n 4 "$log" | while IFS= read -r whined; do note "    $whined"; done
      sm_music_log fail music-install "$artist — $title" "" "nothing playable came down: $(sm_fetch_reason "$log")"
      rm -rf "$work"
      return 1
    fi

    for f in "''${files[@]}"; do
      if sm_music_place "$f" "$artist" "$album"; then
        dest="$SM_PLACED_AT"
        placed=$((placed + 1))
        printf '  %s✓%s %s%s%s\n' "$C_SUCCESS" "$C_RESET" "$C_DIM" "$dest" "$C_RESET"
        sm_music_log success music-install "$artist — $title" "$(sm_loc_path "$SM_ARTISTS")/$dest"
      else
        fail "  could not write to $SM_ARTISTS"
        # The reason, not just the fact. Every one of these has a different fix
        # and the difference is invisible without it.
        [ -z "$SM_LOC_ERR" ] || printf '%s\n' "$SM_LOC_ERR" \
          | while IFS= read -r whined; do note "    $whined"; done
        case "$SM_LOC_ERR" in
          *"Host key verification failed"*)
            note "    the host is not in ~/.ssh/known_hosts — connect once with ssh to accept its key" ;;
          *"Permission denied"*)
            note "    check the key and the directory's ownership on that host" ;;
          *"unknown option"*|*"--mkpath"*)
            note "    that host's rsync may be too old for --mkpath (needs 3.2.3+)" ;;
        esac
        sm_music_log fail music-install "$artist — $title" "" "could not write to $SM_ARTISTS: $(head -n 1 <<< "$SM_LOC_ERR")"
      fi
    done

    rm -rf "$work"

    # --no-skip means "install it anyway, overwriting what is there". Writing
    # the new file covers the case where it lands on the same name; this covers
    # the case where the copy you already had was filed under a different one.
    #
    # Only for an `installed` match — artist *and* title — never for `maybe`,
    # which is a title match under some other artist and is very often a
    # different recording. Deleting on that evidence would lose a cover.
    if [ "$replace" = "1" ] && [ "$state" = "installed" ] && [ "$placed" -gt 0 ]; then
      sm_music_replace_matches "$row" "$SM_PLACED_REL"
    fi

    [ "$placed" -gt 0 ]
  }

  sm_music_replace_matches() {
    local row="$1" written="$2" old removed=0
    while IFS= read -r old; do
      [ -n "$old" ] || continue
      # Skip the file this run just wrote, and only that one. Comparing against
      # its *directory* instead — which this did at first — skips every match in
      # the same album, and the older copy being replaced is virtually always in
      # the same album. The result looked like it worked and replaced nothing.
      [ "$old" = "$written" ] && continue
      if sm_loc_sh "$SM_ARTISTS" "rm -f -- $(sm_q "$(sm_loc_path "$SM_ARTISTS")/$old")" >/dev/null 2>&1; then
        removed=$((removed + 1))
        printf '  %s−%s %s%s%s\n' "$C_WARNING" "$C_RESET" "$C_DIM" "$old" "$C_RESET"
        sm_music_log success music-replace "$old" "$dest"
      fi
    done < <(jq -r '.matches[]?.rel // empty' <<< "$row")
    [ "$removed" -eq 0 ] || note "  replaced $removed older copy(ies)"
  }

  # --- sources ----------------------------------------------------------------

  # Deezer's search, normalized. Its results are the primary source: a real
  # artist, album and track number, and a lossless file.
  #
  # Paged, because Deezer caps a search page at 100 no matter what `limit` asks
  # for. Requesting 200 does not fail, it silently returns 100 — which is
  # exactly what "--limit is not getting more" looks like from the outside. The
  # `next` link is followed until the requested count is reached or the results
  # run out.
  sm_src_deezer_search() {
    local query="$1" limit="$2" kind="''${3:-track}"
    local endpoint rows_prog acc page got want index=0

    case "$kind" in
      artist)   endpoint="search/artist";   rows_prog="$SM_JQ_DEEZER_ARTIST_ROWS" ;;
      album)    endpoint="search/album";    rows_prog="$SM_JQ_DEEZER_ALBUM_ROWS" ;;
      playlist) endpoint="search/playlist"; rows_prog="$SM_JQ_DEEZER_PLAYLIST_ROWS" ;;
      *)        endpoint="search";          rows_prog="$SM_JQ_DEEZER_ROWS" ;;
    esac

    # Pages accumulate in a file, one JSON array per page, and jq -s adds them
    # up at the end. Not a shell variable handed to --argjson: a hundred Deezer
    # track objects is far past the argument-length limit, and the failure is
    # the same "Argument list too long" that broke the deep check — from the
    # same mistake, made twice.
    acc="$(mktemp)"
    : > "$acc"
    while [ "$index" -lt "$limit" ]; do
      want=$((limit - index))
      [ "$want" -gt 100 ] && want=100
      if ! page="$(curl -fsS --get --data-urlencode "q=$query" \
                   "https://api.deezer.com/$endpoint?limit=$want&index=$index" 2>/dev/null)"; then
        break
      fi
      got="$(jq '.data | length' <<< "$page" 2>/dev/null || echo 0)"
      [ "$got" -gt 0 ] || break
      jq -c '[ .data[]? ]' <<< "$page" >> "$acc"
      index=$((index + got))
      # Short page means the results ran out before the limit did.
      [ "$got" -lt "$want" ] && break
    done

    jq -c -s '{ data: (add // []) }' "$acc" \
      | jq -c --arg album "" -f "$rows_prog" 2>/dev/null || printf '%s' '[]'
    rm -f "$acc"
  }

  # YouTube's, normalized to the same shape. Second by design — one string of
  # metadata and a lossy stream — but it has what Deezer does not.
  sm_src_youtube_search() {
    local query="$1" limit="$2" response
    response="$(sm_yt_search "$query" "$limit")"
    jq -c -f "$SM_JQ_YOUTUBE_ROWS" <<< "$response" 2>/dev/null || printf '%s' '[]'
  }

  # Both sources, Deezer's results first, annotated against the library.
  #
  # The two searches run at the same time: yt-dlp takes a couple of seconds and
  # Deezer takes a fraction of one, and waiting for them in turn would make
  # every search as slow as the sum.
  sm_music_search_rows() {
    local query="$1" limit="$2" sources="$3" kind="''${4:-track}" yt_limit="''${5:-}"
    local dz_file yt_file merged

    dz_file="$(mktemp)"; yt_file="$(mktemp)"
    printf '%s' '[]' > "$dz_file"; printf '%s' '[]' > "$yt_file"

    [ -n "$yt_limit" ] || yt_limit="$SM_YT_LIMIT"

    case "$sources" in
      deezer|both) sm_src_deezer_search "$query" "$limit" "$kind" > "$dz_file" & ;;
    esac
    # YouTube has no notion of an artist or a playlist worth searching for, so
    # the other types are Deezer-only rather than half-populated.
    case "$sources" in
      youtube|both)
        [ "$kind" = "track" ] && sm_src_youtube_search "$query" "$yt_limit" > "$yt_file" & ;;
    esac
    wait

    merged="$(jq -c -s 'add' "$dz_file" "$yt_file" 2>/dev/null || printf '%s' '[]')"
    rm -f "$dz_file" "$yt_file"

    jq -c --slurpfile ix "$SM_INDEX" -f "$SM_JQ_ANNOTATE" <<< "$merged" 2>/dev/null \
      || printf '%s' '[]'
  }

  # --- search -----------------------------------------------------------------

  cmd_music_search() {
    local query="" limit="$SM_SEARCH_LIMIT" refresh=0 as_json=0 sources="both"
    local kind="track" yt_limit=""

    while [ "$#" -gt 0 ]; do
      case "$1" in
        --limit)
          if [ -z "''${2:-}" ]; then fail "--limit needs a number"; return 1; fi
          # Asking for more results means more from every source, not more
          # Deezer and the same ten from YouTube.
          limit="$2"; yt_limit="$2"; shift 2 ;;
        --type)
          case "''${2:-}" in
            track|artist|album|playlist) kind="$2"; shift 2 ;;
            *) fail "--type takes track, artist, album or playlist"; return 1 ;;
          esac ;;
        --source)
          case "''${2:-}" in
            deezer|youtube|both) sources="$2"; shift 2 ;;
            *) fail "--source takes deezer, youtube or both"; return 1 ;;
          esac ;;
        --json) as_json=1; shift ;;
        --refresh) refresh=1; shift ;;
        --) shift; while [ "$#" -gt 0 ]; do query="''${query:+$query }$1"; shift; done ;;
        -*) fail "unknown option: $1"; return 1 ;;
        *) query="''${query:+$query }$1"; shift ;;
      esac
    done

    if [ -z "$query" ]; then
      fail 'Usage: sm music search "<name>"'
      return 1
    fi
    sm_music_ready || return 1

    # --json is for a runner, and a runner wants data on stdout and nothing
    # else. The index notice would otherwise land in the middle of it.
    if [ "$as_json" -eq 1 ]; then
      sm_music_index_ensure "$refresh" >&2
    else
      sm_music_index_ensure "$refresh"
    fi

    local rows count
    rows="$(sm_music_search_rows "$query" "$limit" "$sources" "$kind" "$yt_limit")"
    count="$(jq 'length' <<< "$rows")"

    if [ "$as_json" -eq 1 ]; then
      # Everything a caller needs to render the list itself, including whether
      # each result is already in the library and what it matched.
      jq --arg query "$query" \
         '{ query: $query, count: length,
            results: map({ src, kind: (.kind // "track"), id, link,
                           artist, title, album, duration,
                           detail: (.detail // ""),
                           first, state,
                           installed: (.state == "installed"),
                           matches }) }' <<< "$rows"
      return 0
    fi

    if [ "$count" -eq 0 ]; then
      warn "nothing found for: $query"
      return 1
    fi

    local rowfile menufile
    rowfile="$(mktemp)"; printf '%s' "$rows" > "$rowfile"
    menufile="$(mktemp)"

    local i state src rkind artist title album dur detail mark color tag line
    while IFS=$'\t' read -r i state src rkind artist title album dur detail; do
      case "$state" in
        installed) mark="●"; color="$C_SUCCESS" ;;
        maybe)     mark="◐"; color="$C_WARNING" ;;
        list)      mark="▸"; color="$C_INFO" ;;
        *)         mark="○"; color="$C_MUTED" ;;
      esac
      case "$src" in
        youtube) tag="yt" ;;
        *)       tag="dz" ;;
      esac
      line="$color$mark$C_RESET ''${C_DIM}$tag$C_RESET $C_ACCENT$artist$C_RESET"
      [ -z "$title" ] || line="$line — $title"
      if [ "$rkind" = "track" ]; then
        line="$line  ''${C_DIM}[$album] $(sm_duration "$dur")$C_RESET"
      else
        line="$line  ''${C_DIM}($rkind, $detail)$C_RESET"
      fi
      printf '%s\t%s\n' "$i" "$line" >> "$menufile"
    done < <(jq -r '.[] | [ (.i | tostring), .state, .src, (.kind // "track"), .artist, .title, .album, (.duration | tostring), (.detail // "") ] | @tsv' <<< "$rows")

    local picked
    # fzf's exit status is 130 when you press escape, which is a decision, not
    # an error — hence the `|| true` and the empty check below.
    picked="$(fzf --ansi --multi --delimiter=$'\t' --with-nth=2.. \
                  --prompt='music> ' \
                  --header='enter: install   tab: pick several   dz deezer  yt youtube   ● installed   ◐ same title, other artist   ○ new' \
                  --preview="jq -r --argjson i {1} -f $SM_JQ_PREVIEW $(sm_q "$rowfile")" \
                  --preview-window=right,46%,wrap \
                  < "$menufile" | cut -f1)" || true

    rm -f "$menufile"

    if [ -z "$picked" ]; then
      rm -f "$rowfile"
      note "nothing selected"
      return 0
    fi

    sm_music_lock
    local idx installed=0
    while IFS= read -r idx; do
      [ -n "$idx" ] || continue
      local row rkind rlink
      row="$(jq -c --argjson i "$idx" '.[] | select(.i == $i)' "$rowfile")"
      rkind="$(jq -r '.kind // "track"' <<< "$row")"
      if [ "$rkind" != "track" ]; then
        # An artist, album or playlist was picked: pull in what it contains,
        # skipping the tracks already owned, exactly as a pasted link would.
        rlink="$(jq -r '.link' <<< "$row")"
        cmd_music_install "$rlink" && installed=$((installed + 1))
      # Picked by hand from a list that already said "installed", so this is a
      # deliberate re-install: replace rather than skip.
      elif sm_music_install_row "$row" 1; then
        installed=$((installed + 1))
      fi
    done <<< "$picked"

    rm -f "$rowfile"
    [ "$installed" -eq 0 ] || sm_music_after_install
  }

  # --- install ----------------------------------------------------------------

  # Which service a link belongs to, and what it points at.
  # Prints "<service> <kind> <id>".
  sm_link_kind() {
    local url="$1" bare kind id

    # A share link — link.deezer.com/s/…, deezer.page.link/… — carries no type
    # or id, only a redirect to one. These are what the Deezer app's share
    # button produces, so they are the links a person actually has to hand;
    # rejecting them as "not a Deezer link" was wrong in the most common case.
    case "$url" in
      *link.deezer.com/*|*deezer.page.link/*|*dzr.page.link/*)
        url="$(curl -fsSL -o /dev/null -w '%{url_effective}' --max-time 20 -- "$url" 2>/dev/null || printf '%s' "$url")"
        ;;
    esac

    case "$url" in
      # *youtube.com/* already covers music.youtube.com.
      *youtube.com/*|*youtu.be/*)
        printf 'youtube video %s' "$url"
        return 0
        ;;
    esac

    bare="''${url%%\?*}"
    case "$bare" in
      *deezer.com/*|*deezer.page.link/*)
        for kind in track album playlist artist; do
          case "$bare" in
            *"/$kind/"*)
              id="''${bare##*/"$kind"/}"
              id="''${id%%/*}"
              case "$id" in
                ""|*[!0-9]*) ;;
                *) printf 'deezer %s %s' "$kind" "$id"; return 0 ;;
              esac
              ;;
          esac
        done
        return 1
        ;;
    esac

    # A bare number is the one unambiguous shorthand worth keeping: it is a
    # Deezer track id, which is what `sm music search --json` hands back.
    case "$bare" in
      ""|*[!0-9]*) return 1 ;;
      *) printf 'deezer track %s' "$bare"; return 0 ;;
    esac
  }

  # Every page of a Deezer collection endpoint, as one `.data` array.
  #
  # Deezer caps a page at a few dozen entries and puts the rest behind `next`,
  # so an album link that resolves to twelve tracks and a playlist link that
  # resolves to four hundred have to be the same code path or the second one
  # silently installs a quarter of itself.
  # Where the API's refusal is left, so the caller can say why rather than
  # reporting an empty collection.
  #
  # A file, not a variable. sm_link_rows is called inside a command
  # substitution, and a command substitution is a subshell — a variable set in
  # there is gone before the caller can read it, which is how "Deezer refused
  # this" silently became "that link names no tracks" again. The caller creates
  # the file and reads it afterwards; only the path crosses the boundary.
  SM_DEEZER_ERRFILE=""

  sm_deezer_collect() {
    local url="$1" page acc data err
    acc="$(mktemp)"
    : > "$acc"
    page="$url"
    while [ -n "$page" ]; do
      data="$(curl -fsS "$page" 2>/dev/null)" || data=""
      if [ -z "$data" ]; then break; fi
      # A Deezer error is HTTP 200 with an `error` object in the body, so it
      # arrives looking exactly like an empty result. Left undetected, a
      # playlist that needs authentication reports "that link names no tracks",
      # which sends you looking for the wrong problem entirely.
      err="$(jq -r '.error.message // empty' <<< "$data" 2>/dev/null || printf "")"
      if [ -n "$err" ]; then
        [ -z "$SM_DEEZER_ERRFILE" ] || printf '%s' "$err" > "$SM_DEEZER_ERRFILE"
        break
      fi
      jq -c '[ .data[]? ]' <<< "$data" >> "$acc"
      page="$(jq -r '.next // empty' <<< "$data")"
    done
    jq -c -s '{ data: (add // []) }' "$acc"
    rm -f "$acc"
  }

  # A link -> the normalized rows it names.
  sm_link_rows() {
    local service="$1" kind="$2" id="$3" response album=""

    case "$service" in
      youtube)
        # One video, resolved through the same flat extraction the search uses,
        # so a link and a search result become the same row.
        response="$(yt-dlp --no-warnings --quiet --flat-playlist --dump-single-json \
                    --extractor-args "youtube:player_client=$SM_YT_CLIENTS" \
                    -- "$id" 2>/dev/null || printf '%s' '{}')"
        jq -c '{ entries: [ . ] }' <<< "$response" \
          | jq -c -f "$SM_JQ_YOUTUBE_ROWS"
        ;;
      deezer)
        case "$kind" in
          track)
            response="$(curl -fsS "https://api.deezer.com/track/$id" 2>/dev/null)" || return 1
            jq -c '{ data: [ . ] }' <<< "$response" \
              | jq -c --arg album "" -f "$SM_JQ_DEEZER_ROWS"
            ;;
          album)
            # The tracks endpoint omits the album title on every entry, so it
            # is fetched once and threaded in — otherwise a whole album files
            # itself under the track names as if each were a single.
            album="$(curl -fsS "https://api.deezer.com/album/$id" 2>/dev/null \
                     | jq -r '.title // ""' 2>/dev/null || printf "")"
            sm_deezer_collect "https://api.deezer.com/album/$id/tracks?limit=300" \
              | jq -c --arg album "$album" -f "$SM_JQ_DEEZER_ROWS"
            ;;
          playlist)
            sm_deezer_collect "https://api.deezer.com/playlist/$id/tracks?limit=300" \
              | jq -c --arg album "" -f "$SM_JQ_DEEZER_ROWS"
            ;;
          artist)
            sm_deezer_collect "https://api.deezer.com/artist/$id/top?limit=100" \
              | jq -c --arg album "" -f "$SM_JQ_DEEZER_ROWS"
            ;;
          *) return 1 ;;
        esac
        ;;
      *) return 1 ;;
    esac
  }

  # Downloads started by this command so far, for --limit.
  SM_INSTALL_DOWNLOADS=0

  cmd_music_install() {
    local no_skip=0 whole=0 rows_file="" limit=0 url status=0
    local -a urls=()

    while [ "$#" -gt 0 ]; do
      case "$1" in
        --no-skip) no_skip=1; shift ;;
        --whole) whole=1; shift ;;
        --rows)
          if [ -z "''${2:-}" ]; then fail "--rows needs a file"; return 1; fi
          rows_file="$2"; shift 2 ;;
        --limit)
          if [ -z "''${2:-}" ]; then fail "--limit needs a number"; return 1; fi
          limit="$2"; shift 2 ;;
        --) shift; urls+=("$@"); break ;;
        -*) fail "unknown option: $1"; return 1 ;;
        *) urls+=("$1"); shift ;;
      esac
    done

    if [ "''${#urls[@]}" -eq 0 ] && [ -z "$rows_file" ]; then
      fail "Usage: sm music install <deezer or youtube link>... [--no-skip]"
      return 1
    fi
    sm_music_ready || return 1
    sm_music_lock
    sm_music_index_ensure 0
    SM_INSTALL_DOWNLOADS=0

    # Rows another program already has (sm music lists): the normalized shape
    # a search makes, so no lookup per song is needed, only the check against
    # the library.
    if [ -n "$rows_file" ]; then
      local rows
      if ! rows="$(jq -c --slurpfile ix "$SM_INDEX" -f "$SM_JQ_ANNOTATE" "$rows_file")"; then
        fail "could not read the rows in $rows_file"
        return 1
      fi
      sm_music_install_rows "$rows" "$no_skip" "$limit"
      return
    fi

    # Several links are installed one after the other, each against the
    # library as the one before left it, so a song two of them share is
    # installed once.
    for url in "''${urls[@]}"; do
      sm_music_install_link "$url" "$no_skip" "$whole" "$limit" || status=1
    done
    return "$status"
  }

  # One link: the songs it names, minus the ones already here, installed.
  sm_music_install_link() {
    local url="$1" no_skip="$2" whole="$3" limit="$4"
    local parsed service kind id

    if ! parsed="$(sm_link_kind "$url")"; then
      fail "not a Deezer or YouTube link: $url"
      note "takes a track, album, playlist or artist link from Deezer, or a YouTube video"
      return 1
    fi
    read -r service kind id <<< "$parsed"

    if [ "$whole" -eq 1 ]; then
      sm_music_install_whole "$url"
      return
    fi

    local raw rows count deezer_err=""
    SM_DEEZER_ERRFILE="$(mktemp)"
    : > "$SM_DEEZER_ERRFILE"

    if ! raw="$(sm_link_rows "$service" "$kind" "$id")" || [ -z "$raw" ]; then
      deezer_err="$(cat "$SM_DEEZER_ERRFILE" 2>/dev/null || printf "")"
      rm -f "$SM_DEEZER_ERRFILE"; SM_DEEZER_ERRFILE=""
      if [ -n "$deezer_err" ]; then
        fail "Deezer refused that $kind: $deezer_err"
      else
        fail "could not read that $service $kind"
      fi
      return 1
    fi

    deezer_err="$(cat "$SM_DEEZER_ERRFILE" 2>/dev/null || printf "")"
    rm -f "$SM_DEEZER_ERRFILE"; SM_DEEZER_ERRFILE=""

    rows="$(jq -c --slurpfile ix "$SM_INDEX" -f "$SM_JQ_ANNOTATE" <<< "$raw")"
    count="$(jq 'length' <<< "$rows")"
    if [ "$count" -eq 0 ]; then
      if [ -n "$deezer_err" ]; then
        fail "Deezer refused that $kind: $deezer_err"
        case "$deezer_err" in
          *"access token"*|*"OAuth"*|*"Permission"*)
            note "it is a private or personal collection — the public API cannot list it"
            note "deemix can still fetch it whole, since it logs in with your ARL:"
            note "  sm music install $url --whole"
            ;;
        esac
      else
        fail "that link names no tracks"
      fi
      return 1
    fi

    [ "$count" -eq 1 ] || note "$count tracks from that $kind"
    if [ "$service" = deezer ] && [ "$kind" = playlist ] && [ -n "$SM_PLAYLISTS" ]; then
      sm_music_install_playlist "$id" "$rows" "$no_skip" "$limit"
      return
    fi
    sm_music_install_rows "$rows" "$no_skip" "$limit"
  }

  # A Deezer playlist installed from its link is written as an MPD playlist
  # too, so the phone's MPD (Syncthing carries the folder) has it as a
  # playlist and not only as loose songs. Same name as the ones `sm music
  # lists` writes, "(deezer) <name>.m3u", so one of the account's own
  # playlists installed by hand is one file, not two.
  #
  # Only the songs that are here go in, in the playlist's order, read from
  # what the install said about each row: installed now, or already owned
  # and where. Installing the link again after a failed or deferred song
  # writes it in.
  sm_music_install_playlist() {
    local id="$1" rows="$2" no_skip="$3" limit="$4"
    local outer="''${SM_RESULTS_FILE:-}" results rc=0 title name prefix lines n whined

    results="$(mktemp)"
    SM_RESULTS_FILE="$results"
    sm_music_install_rows "$rows" "$no_skip" "$limit" || rc=$?
    SM_RESULTS_FILE="$outer"
    [ -z "$outer" ] || cat "$results" >> "$outer"

    prefix="''${SM_ARTISTS%/}"
    prefix="''${prefix##*/}"
    lines="$(jq -r --arg p "$prefix" \
      'select((.state == "installed" or .state == "owned") and .rel != "") | $p + "/" + .rel' \
      "$results" 2>/dev/null || true)"
    rm -f "$results"
    if [ -z "$lines" ]; then
      note "no playlist written: none of its songs are in the library yet"
      return "$rc"
    fi

    title="$(curl -fsS "https://api.deezer.com/playlist/$id" 2>/dev/null \
             | jq -r '.title // empty' 2>/dev/null || true)"
    [ -n "$title" ] || title="playlist $id"
    name="(deezer) $(sm_sanitize "$title").m3u"
    n="$(wc -l <<< "$lines" | tr -d ' ')"

    if sm_loc_write "$SM_PLAYLISTS" "$name" <<< "$lines"; then
      printf '%s♪%s playlist %s%s%s, %s songs\n' "$C_ACCENT" "$C_RESET" "$C_DIM" "$name" "$C_RESET" "$n"
      sm_music_log success music-playlist "$name: $n songs" "$(sm_loc_path "$SM_PLAYLISTS")/$name"
    else
      fail "could not write the playlist $name to $SM_PLAYLISTS"
      [ -z "$SM_LOC_ERR" ] || printf '%s\n' "$SM_LOC_ERR" \
        | while IFS= read -r whined; do note "  $whined"; done
      rc=1
    fi
    return "$rc"
  }

  # Hand a whole link to deemix and file whatever comes back.
  #
  # The escape hatch for a collection the public API will not enumerate — a
  # private playlist, your own loved tracks. deemix authenticates with the ARL
  # and can see those; this tool, reading the open API, cannot.
  #
  # The cost is that nothing can be skipped: without the track list up front
  # there is no way to know what you already own until it has been downloaded.
  # Everything still gets filed by its tags, so the placement is unaffected.
  sm_music_install_whole() {
    local url="$1" work log files f placed=0

    if [ ! -s "$SM_DEEMIX_DIR/.arl" ]; then
      fail "no Deezer ARL at $SM_DEEMIX_DIR/.arl"
      return 1
    fi

    warn "fetching the whole link — nothing can be skipped this way"
    ensure_dir "$SM_STAGING" 0755
    work="$(mktemp -d "$SM_STAGING/sm-XXXXXXXX")"
    log="$work/.fetch.log"

    if ! DEEMIX_DATA_DIR="$SM_DEEMIX_DIR" \
         deemix -b "$SM_BITRATE" -p "$work" "$url" > "$log" 2>&1 < /dev/null; then
      fail "deemix could not fetch it"
      sm_deemix_refused "$log" || true
      tail -n 5 "$log" | while IFS= read -r f; do note "  $f"; done
      rm -rf "$work"
      return 1
    fi

    mapfile -t files < <(find "$work" -type f \( "''${SM_FIND_ARGS[@]}" \) 2>/dev/null || true)
    if [ "''${#files[@]}" -eq 0 ]; then
      fail "nothing playable came down"
      tail -n 5 "$log" | while IFS= read -r f; do note "  $f"; done
      rm -rf "$work"
      return 1
    fi

    for f in "''${files[@]}"; do
      if sm_music_place "$f" "" ""; then
        placed=$((placed + 1))
        printf '  %s✓%s %s%s%s\n' "$C_SUCCESS" "$C_RESET" "$C_DIM" "$SM_PLACED_AT" "$C_RESET"
        sm_music_log success music-install "$(basename "$f")" "$(sm_loc_path "$SM_ARTISTS")/$SM_PLACED_AT"
      fi
    done
    rm -rf "$work"

    printf '%s%s installed%s\n' "$C_SUCCESS" "$placed" "$C_RESET"
    [ "$placed" -eq 0 ] || sm_music_after_install
    [ "$placed" -gt 0 ]
  }

  # One line per row for the program that asked (sm music lists), when it
  # named a file for them: what happened to the song, and where it is now,
  # relative to the artist folder.
  sm_music_result() {
    [ -n "''${SM_RESULTS_FILE:-}" ] || return 0
    jq -c --arg state "$2" --arg rel "$3" \
      '{ id: ((.id // "") | tostring), link: (.link // ""), artist: (.artist // ""),
         title: (.title // ""), state: $state, rel: $rel }' <<< "$1" \
      >> "$SM_RESULTS_FILE" 2>/dev/null || true
  }

  # Songs installed by this run, by "<artist key>:<title key>", with where
  # each went. Deezer gives one recording several ids (the single, the album,
  # the deluxe album); the index only learns of a song once the run ends, so
  # without this a list holding two of them would install it twice.
  declare -A SM_RUN_KEYS=()

  # Install a set of rows, skipping what is already in the library unless told
  # not to. `limit` (0: none) caps the downloads; the rows past it are left
  # for later and said to be.
  #
  # Skipping is the default because the usual reason to paste an album link is
  # that you want the album, not that you want to re-download the four tracks
  # off it you already have.
  sm_music_install_rows() {
    local rows="$1" no_skip="$2" limit="''${3:-0}"
    local n i row state artist title key hit installed=0 skipped=0 failed=0 later=0

    n="$(jq 'length' <<< "$rows")"
    for ((i = 0; i < n; i++)); do
      row="$(jq -c ".[$i]" <<< "$rows")"
      state="$(jq -r '.state' <<< "$row")"
      artist="$(jq -r '.artist' <<< "$row")"
      title="$(jq -r '.title' <<< "$row")"

      hit=""
      if [ "$no_skip" -eq 0 ] && [ "$state" = "installed" ]; then
        hit="$(jq -r '.matches[0].rel // ""' <<< "$row")"
        [ -n "$hit" ] || hit="-"
      elif [ "$no_skip" -eq 0 ]; then
        while IFS= read -r key; do
          if [ -n "$key" ] && [ -n "''${SM_RUN_KEYS[$key]:-}" ]; then
            hit="''${SM_RUN_KEYS[$key]}"
            break
          fi
        done < <(jq -r -f "$SM_JQ_ROW_KEYS" <<< "$row" 2>/dev/null || true)
      fi
      if [ -n "$hit" ]; then
        printf '%s·%s %s%s — %s%s\n' "$C_MUTED" "$C_RESET" "$C_DIM" "$artist" "$title" "$C_RESET"
        skipped=$((skipped + 1))
        sm_music_result "$row" owned "''${hit#-}"
        continue
      fi

      if [ "$limit" -gt 0 ] && [ "$SM_INSTALL_DOWNLOADS" -ge "$limit" ]; then
        later=$((later + 1))
        sm_music_result "$row" deferred ""
        continue
      fi
      SM_INSTALL_DOWNLOADS=$((SM_INSTALL_DOWNLOADS + 1))

      if sm_music_install_row "$row" "$no_skip"; then
        installed=$((installed + 1))
        sm_music_result "$row" installed "$SM_PLACED_REL"
        while IFS= read -r key; do
          [ -z "$key" ] || SM_RUN_KEYS[$key]="$SM_PLACED_REL"
        done < <(jq -r -f "$SM_JQ_ROW_KEYS" <<< "$row" 2>/dev/null || true)
      else
        failed=$((failed + 1))
        sm_music_result "$row" failed ""
      fi
    done

    printf '%s%s installed%s' "$C_SUCCESS" "$installed" "$C_RESET"
    [ "$skipped" -eq 0 ] || printf '%s, %s already there%s' "$C_DIM" "$skipped" "$C_RESET"
    [ "$failed" -eq 0 ] || printf '%s, %s failed%s' "$C_ERROR" "$failed" "$C_RESET"
    [ "$later" -eq 0 ] || printf '%s, %s left for the next run%s' "$C_DIM" "$later" "$C_RESET"
    printf '\n'

    [ "$installed" -eq 0 ] || sm_music_after_install
    [ "$failed" -eq 0 ]
  }

  # Everything that has to happen once new files are on disk: tell MPD, then
  # re-read the library so the next search knows about them.
  #
  # The update is aimed at the library root, not at the directory that changed,
  # and that is the whole point. `update <uri>` refreshes a path MPD already
  # has in its database; a track installed by a new artist, or into a new
  # album, lands in a directory MPD has never heard of, and an update aimed
  # there matches nothing. MPD still answers "updating_db", so it looks like it
  # worked — the collection simply never gains the file.
  #
  # Updating the root is not the expensive thing it sounds like: MPD walks
  # directories but skips files whose timestamps have not moved, so this costs
  # a tree stat, not a re-read. `rescan` is the one that reads everything, and
  # it is still not used here.
  sm_music_after_install() {
    if sm_mpd_enabled && sm_mpd_ok; then
      sm_music_mpd_update ""
    fi
    sm_music_index_build >/dev/null 2>&1 || true
    # On the machine that also copies the library to the phone, start a copy
    # now rather than at the next quarter hour. Without a wait: the phone may
    # be away, and that is the mirror's business, not the install's.
    if [ -n "$SM_MIRROR_UNIT" ] && ! sm_loc_remote "$SM_ARTISTS" \
       && command -v systemctl >/dev/null 2>&1; then
      systemctl --user start --no-block "$SM_MIRROR_UNIT" >/dev/null 2>&1 || true
    fi
  }

  # One install at a time on this machine. The room bot, `sm music lists`
  # and a person at a terminal can all install at once otherwise, and each
  # rewrites the index the others are deciding "do I own this" against. The
  # second one waits and says so. Held until the process ends; taking it
  # again in the same process (a search that installs an album) is a no-op.
  SM_LOCKED=0
  sm_music_lock() {
    [ "$SM_LOCKED" = 1 ] && return 0
    ensure_dir "$SM_STATE_DIR" 0755
    exec 7>"$SM_STATE_DIR/music.lock"
    if ! flock -n 7; then
      note "another install is running on this machine; waiting for it…"
      flock 7
    fi
    SM_LOCKED=1
  }

  # --- health -----------------------------------------------------------------

  # The deep pass: ask the machine holding the files to decode them and report
  # the ones that complain.
  #
  # Everything about this is shaped by the library being large and the machine
  # holding it being a phone:
  #
  #   incremental  a file whose modification time has not moved since it was
  #                last decoded is not decoded again. The first run is
  #                expensive; every run after it checks only what changed,
  #                which is normally nothing.
  #   parallel     xargs -P, because a phone has cores and each file is an
  #                independent read
  #   over stdin   the list of paths is piped, not interpolated. Thousands of
  #                paths do not fit in a command line, and finding that out the
  #                hard way is what "Argument list too long" means.
  #
  # Prints {rel: error} for every file known to be broken — this run's findings
  # and everything remembered from before.
  sm_health_deep() {
    # Every informational line here goes to stderr, because this function's
    # *stdout is the result* — a JSON object the caller redirects into a file.
    # `note` prints to stdout, so a progress message left unredirected ends up
    # inside the JSON and jq rejects the lot.
    local limit="''${1:-0}" recheck="''${2:-false}"
    local root pending count results_file merged

    root="$(sm_loc_path "$SM_ARTISTS")"
    ensure_json "$SM_DEEP_CACHE" '{}' 0644 || true

    pending="$(mktemp)"
    # No 2>/dev/null here. Silencing this turned a broken query into an empty
    # list, which reads as "everything has already been checked" — the check
    # reporting success precisely when it is not working.
    if ! jq -r -n --slurpfile ix "$SM_INDEX" --slurpfile cache "$SM_DEEP_CACHE" \
           --argjson limit "$limit" --argjson recheck "$recheck" \
           -f "$SM_JQ_DEEP_PENDING" > "$pending"; then
      fail "could not work out which files still need decoding"
      rm -f "$pending"
      return 1
    fi

    # wc, not `grep -c . || echo 0`: grep exits 1 when it counts nothing, so
    # that idiom prints its own "0" and then appends another, and the result is
    # a two-line string that every numeric test then chokes on.
    count="$(wc -l < "$pending" 2>/dev/null | tr -d ' ')"
    [ -n "$count" ] || count=0

    if [ "$count" -eq 0 ]; then
      note >&2 "every file has been decoded already — nothing changed since"
      rm -f "$pending"
      jq -f "$SM_JQ_DEEP_ERRORS" "$SM_DEEP_CACHE" 2>/dev/null || printf '%s' '{}'
      return 0
    fi

    if ! sm_loc_sh "$SM_ARTISTS" "command -v ffmpeg" >/dev/null 2>&1; then
      warn "no ffmpeg on $(sm_loc_host "$SM_ARTISTS") — skipping the decode pass"
      rm -f "$pending"
      jq -f "$SM_JQ_DEEP_ERRORS" "$SM_DEEP_CACHE" 2>/dev/null || printf '%s' '{}'
      return 0
    fi

    note >&2 "decoding $count file(s) on $(sm_loc_host "$SM_ARTISTS"), $SM_DEEP_JOBS at a time…"

    # The remote reports one line per file, not one per failure, so this end
    # can count them as they arrive and show how far along it is. A pass over
    # thousands of files that prints nothing for twenty minutes is
    # indistinguishable from a hang.
    #
    # Each line also carries the file's length, from its header: a library
    # read from the filesystem has no lengths otherwise, and the duplicate
    # check needs one to tell two songs of one name apart.
    #
    # The paths arrive on stdin newline-separated and become NUL-separated for
    # xargs on the far side. Newline-separated because every other reader here
    # is line-oriented too — the MPD parser, the filesystem scan — so a
    # filename containing a newline is already out of scope, and this keeps the
    # quoting legible.
    results_file="$(mktemp)"
    sm_loc_sh_in "$SM_ARTISTS" "cd $(sm_q "$root") || exit 1
tr '\n' '\0' | xargs -0 -r -P $SM_DEEP_JOBS -I{} sh -c 'e=\$(ffmpeg -v error -i \"\$1\" -f null - 2>&1 | head -1); d=\$(ffprobe -v error -show_entries format=duration -of csv=p=0 \"\$1\" 2>/dev/null | head -1); printf \"%s\\t%s\\t%s\\n\" \"\$1\" \"\$d\" \"\$e\"' _ {}" \
      < "$pending" 2>/dev/null \
      | sm_health_progress "$count" \
      | jq -R -s '
          split("\n") | map(select(length > 0) | split("\t"))
          | map(select(length >= 2))
          | map({ key: .[0],
                  value: { duration: (.[1] | tonumber? // 0 | floor),
                           error: (.[2:] | join("\t")) } })
          | from_entries' \
      > "$results_file" || printf '%s' '{}' > "$results_file"

    if merged="$(jq -n --slurpfile ix "$SM_INDEX" \
                       --slurpfile cache "$SM_DEEP_CACHE" \
                       --slurpfile results "$results_file" \
                       --rawfile checked "$pending" \
                       -f "$SM_JQ_DEEP_MERGE")"; then
      printf '%s\n' "$merged" > "$SM_DEEP_CACHE"
    else
      # Not fatal — the findings below are still valid — but it does mean the
      # next run repeats all this work, which on a real library is the whole
      # point of the cache, so it is said out loud rather than swallowed.
      warn "could not record what was decoded; the next --deep will redo it"
    fi

    rm -f "$pending" "$results_file"
    jq -f "$SM_JQ_DEEP_ERRORS" "$SM_DEEP_CACHE" 2>/dev/null || printf '%s' '{}'
  }

  # Pass a stream through untouched while drawing a progress bar on stderr.
  #
  # stderr, because stdout is the data — the same reason every note in
  # sm_health_deep is redirected. Redrawn on one line with a carriage return,
  # and only when the percentage actually moves, so a slow pass does not scroll
  # the terminal and a fast one does not spend its time printing.
  sm_health_progress() {
    local total="$1" done_=0 pct=0 last=-1 line
    while IFS= read -r line; do
      printf '%s\n' "$line"
      done_=$((done_ + 1))
      [ "$total" -gt 0 ] || continue
      pct=$(( done_ * 100 / total ))
      if [ "$pct" -ne "$last" ]; then
        last="$pct"
        printf '\r%s  %s %s/%s%s' "$C_DIM" "$(progress_bar "$pct")" \
          "$done_" "$total" "$C_RESET" >&2
      fi
    done
    [ "$total" -gt 0 ] && printf '\r%*s\r' 60 "" >&2
    return 0
  }

  cmd_health_songs() {
    local action="" deep=0 as_json=0 assume_yes=0 limit=0 recheck=false

    while [ "$#" -gt 0 ]; do
      case "$1" in
        fix) action=fix; shift ;;
        --deep) deep=1; shift ;;
        --recheck) deep=1; recheck=true; shift ;;
        --limit)
          if [ -z "''${2:-}" ]; then fail "--limit needs a number"; return 1; fi
          limit="$2"; shift 2 ;;
        --json) as_json=1; shift ;;
        --yes|-y) assume_yes=1; shift ;;
        *) fail "unknown option: $1"; return 1 ;;
      esac
    done

    sm_music_ready || return 1
    # --json is for a runner, and a runner wants data on stdout and nothing
    # else — the index notice would otherwise land in the middle of it.
    if [ "$as_json" -eq 1 ]; then
      sm_music_index_ensure 1 >&2
    else
      sm_music_index_ensure 1
    fi

    # Through a file, never --argjson. The deep pass produces one entry per
    # broken file and the whole thing was being handed to jq on the command
    # line, which on a real library is megabytes and dies with "Argument list
    # too long" — the one case where the feature matters most.
    local deep_file report
    deep_file="$(mktemp)"
    if [ "$deep" -eq 0 ]; then
      printf '%s\n' '{}' > "$deep_file"
    else
      sm_health_deep "$limit" "$recheck" > "$deep_file" || printf '%s\n' '{}' > "$deep_file"
    fi

    report="$(jq -n --slurpfile ix "$SM_INDEX" \
                   --slurpfile deepfile "$deep_file" \
                   --argjson minDuration "$SM_MIN_DURATION" \
                   -f "$SM_JQ_HEALTH_SONGS")"
    rm -f "$deep_file"

    ensure_dir "''${SM_HEALTH%/*}" 0755
    printf '%s\n' "$report" > "$SM_HEALTH"

    if [ "$as_json" -eq 1 ]; then
      printf '%s\n' "$report"
      return 0
    fi

    local rows rel artist title problems dur
    rows="$(jq 'length' <<< "$report")"

    table_begin "broken songs"
    table_columns problem artist title length file
    table_align l l l r l
    table_empty "nothing wrong with $(jq -r '.count' "$SM_INDEX") songs" success
    while IFS=$'\t' read -r problems artist title dur rel; do
      [ -n "$rel" ] || continue
      table_row "$(cell error "$problems")" "$artist" "$title" \
        "$(sm_duration "$dur")" "$(cell dim "$(truncate_tail "$rel" 54)")"
    done < <(jq -r '.[] | [ (.problems | join(",")), .artist, .title, (.duration | tostring), .rel ] | @tsv' <<< "$report")
    table_end

    [ "$rows" -gt 0 ] || return 0
    if [ "$action" != "fix" ]; then
      note "pass 'fix' to reinstall them"
      return 0
    fi

    # Downloading is the expensive, irreversible half. On a library this size a
    # check can legitimately flag hundreds of tracks, and `fix` would quietly
    # spend an hour and a lot of the phone's storage re-fetching them.
    if [ "$assume_yes" -eq 0 ]; then
      local answer
      printf '%sreinstall %s song(s), overwriting what is there? [y/N] %s' \
        "$C_WARNING" "$rows" "$C_RESET"
      read -r answer
      case "$answer" in
        y|Y|yes|YES) ;;
        *) note "nothing reinstalled"; return 0 ;;
      esac
    fi

    sm_music_lock
    sm_health_songs_fix "$report"
  }

  # Put back what is broken: Deezer first, YouTube when Deezer has nothing that
  # is actually the same song.
  sm_health_songs_fix() {
    local report="$1" n i entry artist title link fixed=0 unfixable=0

    n="$(jq 'length' <<< "$report")"
    for ((i = 0; i < n; i++)); do
      entry="$(jq -c ".[$i]" <<< "$report")"
      artist="$(jq -r '.artist' <<< "$entry")"
      title="$(jq -r '.title' <<< "$entry")"

      if [ -z "$title" ]; then
        # Nothing to search for. A file with no title and no artist cannot be
        # looked up, only looked at.
        warn "cannot identify $(jq -r '.rel' <<< "$entry")"
        unfixable=$((unfixable + 1))
        continue
      fi

      link="$(sm_health_find_source "$artist" "$title")"
      if [ -z "$link" ]; then
        warn "no source for $artist — $title"
        unfixable=$((unfixable + 1))
        continue
      fi

      # --no-skip: the whole point is to overwrite the copy that is broken.
      if cmd_music_install "$link" --no-skip >/dev/null 2>&1; then
        printf '%s✓%s %s — %s\n' "$C_SUCCESS" "$C_RESET" "$artist" "$title"
        sm_music_log success music-heal "$artist — $title" "$link"
        fixed=$((fixed + 1))
      else
        fail "could not reinstall $artist — $title"
        sm_music_log fail music-heal "$artist — $title" "$link"
        unfixable=$((unfixable + 1))
      fi
    done

    printf '%s%s repaired%s' "$C_SUCCESS" "$fixed" "$C_RESET"
    [ "$unfixable" -eq 0 ] || printf '%s, %s left alone%s' "$C_WARNING" "$unfixable" "$C_RESET"
    printf '\n'
  }

  # A replacement for one broken song, or "".
  #
  # Deezer is asked first and only believed when the result is the same
  # recording — same artist key, same title key. A search for a track Deezer
  # does not carry returns something confidently wrong, and overwriting a
  # corrupt file with the wrong song is worse than leaving it corrupt. When
  # that check fails, YouTube gets the same question under the same rule.
  sm_health_find_source() {
    local artist="$1" title="$2" rows link

    rows="$(sm_src_deezer_search "$artist $title" 10)"
    link="$(jq -r --arg artist "$artist" --arg title "$title" \
              -f "$SM_JQ_BEST_MATCH" <<< "$rows" 2>/dev/null || printf "")"
    if [ -n "$link" ]; then printf '%s' "$link"; return 0; fi

    rows="$(sm_src_youtube_search "$artist $title" "$SM_YT_LIMIT")"
    link="$(jq -r --arg artist "$artist" --arg title "$title" \
              -f "$SM_JQ_BEST_MATCH" <<< "$rows" 2>/dev/null || printf "")"
    printf '%s' "$link"
  }

  # The library predates this tool, and the script that filled it wrote a
  # directory per *credit line*: "Ceza;Killa Hakan" sits beside "Ceza", holding
  # tracks that belong in it. This folds those back in, under the same
  # first-artist rule new downloads follow.
  cmd_health_folders() {
    local action="" force=0 assume_yes=0 as_json=0 plan rows

    while [ "$#" -gt 0 ]; do
      case "$1" in
        fix) action=fix; shift ;;
        --force) force=1; shift ;;
        --yes|-y) assume_yes=1; shift ;;
        --json) as_json=1; shift ;;
        *) fail "unknown option: $1"; return 1 ;;
      esac
    done

    sm_music_ready || return 1
    # Always a fresh read, never the cached one: this plan moves files, and a
    # day-old index would plan around folders that have since been renamed,
    # emptied or created.
    sm_music_index_ensure 1

    if ! plan="$(jq -n --slurpfile ix "$SM_INDEX" -f "$SM_JQ_HEALTH_FOLDERS")"; then
      fail "could not work out what to move"
      return 1
    fi

    if [ "$as_json" -eq 1 ]; then
      printf '%s\n' "$plan"
      return 0
    fi

    rows="$(jq 'length' <<< "$plan")"

    local from to files albums
    table_begin "multi-artist folders"
    table_columns from to tracks albums
    table_align l l r r
    table_empty "nothing to tidy — every folder names one artist" success
    while IFS=$'\t' read -r from to files albums; do
      [ -n "$from" ] || continue
      table_row "$(cell warning "$from")" "$(cell success "$to")" "$files" "$albums"
    done < <(jq -r '.[] | [ .from, .to, (.files | tostring), (.albums | length | tostring) ] | @tsv' <<< "$plan")
    table_end

    [ "$rows" -gt 0 ] || return 0

    if [ "$action" != "fix" ]; then
      note "pass 'fix' to move them"
      return 0
    fi

    if [ "$assume_yes" -eq 0 ]; then
      local answer prompt="move $rows folders?"
      [ "$force" -eq 0 ] || prompt="move $rows folders, DELETING duplicates that are already in the target?"
      printf '%s%s [y/N] %s' "$C_WARNING" "$prompt" "$C_RESET"
      read -r answer
      case "$answer" in
        y|Y|yes|YES) ;;
        *) note "nothing moved"; return 0 ;;
      esac
    fi

    sm_music_lock
    local loc left moved=0
    while IFS=$'\t' read -r loc from to; do
      [ -n "$from" ] || continue
      if left="$(sm_loc_merge "$loc" "$from" "$to" "$force" 2>/dev/null)"; then
        moved=$((moved + 1))
        if [ -n "$left" ] && [ "$left" != "0" ]; then
          warn "$from -> $to: $left file(s) already existed and were left in place"
        else
          printf '%s✓%s %s%s%s -> %s\n' "$C_SUCCESS" "$C_RESET" "$C_DIM" "$from" "$C_RESET" "$to"
        fi
        sm_music_log success music-tidy "$from" "$to"
      else
        fail "could not move $from"
        sm_music_log fail music-tidy "$from" ""
      fi
    done < <(jq -r '.[] | [ .loc, .from, .to ] | @tsv' <<< "$plan")

    note "$moved folder(s) tidied"
    if sm_mpd_enabled && sm_mpd_ok; then
      note "telling MPD to re-read the collection…"
      sm_music_mpd_update ""
    fi
    sm_music_index_build >/dev/null 2>&1 || true
  }

  # The same song, more than once in the library.
  #
  # Grouped on the same normalized key the "already installed" check uses, so
  # what counts as a duplicate here is exactly what counts as owned there — two
  # files with different names, tags and formats are still one song.
  #
  # Which copy survives is decided rather than arbitrary: a copy the deep check
  # found broken never wins, lossless beats lossy, longer beats shorter (a
  # truncated copy is shorter than a whole one), and the shortest path breaks
  # the tie so a dry run and the fix that follows it agree.
  cmd_health_duplicated() {
    local action="" assume_yes=0 as_json=0 across=false plan rows

    while [ "$#" -gt 0 ]; do
      case "$1" in
        fix) action=fix; shift ;;
        --across-albums) across=true; shift ;;
        --yes|-y) assume_yes=1; shift ;;
        --json) as_json=1; shift ;;
        *) fail "unknown option: $1"; return 1 ;;
      esac
    done

    sm_music_ready || return 1
    if [ "$as_json" -eq 1 ]; then
      sm_music_index_ensure 1 >&2
    else
      sm_music_index_ensure 1
    fi

    ensure_json "$SM_DEEP_CACHE" '{}' 0644 || true
    local broken_file
    broken_file="$(mktemp)"
    jq -f "$SM_JQ_DEEP_ERRORS" "$SM_DEEP_CACHE" > "$broken_file" 2>/dev/null \
      || printf '%s' '{}' > "$broken_file"

    if ! plan="$(jq -n --slurpfile ix "$SM_INDEX" --slurpfile broken "$broken_file" \
                 --slurpfile deep "$SM_DEEP_CACHE" \
                 --argjson acrossAlbums "$across" \
                 -f "$SM_JQ_HEALTH_DUPLICATES")"; then
      rm -f "$broken_file"
      fail "could not work out what is duplicated"
      return 1
    fi
    rm -f "$broken_file"

    if [ "$as_json" -eq 1 ]; then
      printf '%s\n' "$plan"
      return 0
    fi

    # Songs with no known length sit this check out (see the jq program); say
    # how many, since "no duplicates" is otherwise read as "none at all".
    local unknown
    unknown="$(jq -n --slurpfile ix "$SM_INDEX" --slurpfile deep "$SM_DEEP_CACHE" \
      '[ $ix[0].tracks[]? | select((.duration // 0) == 0 and ($deep[0][.rel].duration // 0) == 0) ] | length' \
      2>/dev/null || echo 0)"
    if [ "$unknown" -gt 0 ]; then
      note "$unknown song(s) of unknown length were left out; sm music health check-songs --deep learns their lengths"
    fi

    rows="$(jq 'length' <<< "$plan")"

    local artist title copies keep extra
    table_begin "duplicated songs"
    table_columns artist title copies keeping
    table_align l l r l
    table_empty "no song is in the library twice" success
    while IFS=$'\t' read -r artist title copies keep; do
      [ -n "$keep" ] || continue
      table_row "$artist" "$title" "$copies" "$(cell dim "$(truncate_tail "$keep" 52)")"
    done < <(jq -r '.[] | [ .artist, .title, (.copies | tostring), .keep ] | @tsv' <<< "$plan")
    table_end

    [ "$rows" -gt 0 ] || return 0

    extra="$(jq '[ .[].drop | length ] | add' <<< "$plan")"

    if [ "$action" != "fix" ]; then
      note "$extra extra copy(ies) — pass 'fix' to delete them"
      return 0
    fi

    if [ "$assume_yes" -eq 0 ]; then
      local answer
      printf '%sdelete %s duplicate file(s), keeping the best copy of each? [y/N] %s' \
        "$C_WARNING" "$extra" "$C_RESET"
      read -r answer
      case "$answer" in
        y|Y|yes|YES) ;;
        *) note "nothing deleted"; return 0 ;;
      esac
    fi

    sm_music_lock
    local loc rel removed=0
    while IFS=$'\t' read -r loc rel; do
      [ -n "$rel" ] || continue
      if sm_loc_sh "$loc" "rm -f -- $(sm_q "$(sm_loc_path "$loc")/$rel")" >/dev/null 2>&1; then
        removed=$((removed + 1))
        printf '%s−%s %s%s%s\n' "$C_WARNING" "$C_RESET" "$C_DIM" "$rel" "$C_RESET"
        sm_music_log success music-dedupe "$rel" ""
      else
        fail "could not delete $rel"
        sm_music_log fail music-dedupe "$rel" ""
      fi
    done < <(jq -r '.[] | .loc as $l | .drop[] | [ $l, .rel ] | @tsv' <<< "$plan")

    note "$removed duplicate(s) deleted"
    if sm_mpd_enabled && sm_mpd_ok; then
      note "telling MPD to re-read the collection…"
      sm_music_mpd_update ""
    fi
    sm_music_index_build >/dev/null 2>&1 || true
  }

  # --- pull -------------------------------------------------------------------
  #
  # Bring music down from the machine that has it.
  #
  # This laptop's copy of the collection is deliberately empty: everything
  # written here is pushed to mjolnir and the local file is not kept. `pull` is
  # the other direction, on demand — pick what you want to have locally and it
  # arrives at the same path below the local root as it has below the remote
  # one, so `Music/Artists/Ceza/Suspus/x.flac` lands at exactly that, and the
  # sync pair that pushes the other way has nothing to reconcile.
  #
  # Nothing is deleted anywhere. A pull is a copy.

  cmd_music_pull() {
    local query="" albums=0 dry=0 as_json=0

    while [ "$#" -gt 0 ]; do
      case "$1" in
        --albums) albums=1; shift ;;
        --dry-run) dry=1; shift ;;
        --json) as_json=1; shift ;;
        --) shift; while [ "$#" -gt 0 ]; do query="''${query:+$query }$1"; shift; done ;;
        -*) fail "unknown option: $1"; return 1 ;;
        *) query="''${query:+$query }$1"; shift ;;
      esac
    done

    if [ -z "$SM_PULL_SOURCE" ] || [ -z "$SM_PULL_TARGET" ]; then
      fail "no pull pair configured"
      note "set services.storage-manager.music.pull.source and .target"
      return 1
    fi

    local remote_list local_list menufile findsel
    remote_list="$(mktemp)"; local_list="$(mktemp)"; menufile="$(mktemp)"

    # Directories that directly hold music, or the files themselves. Album mode
    # exists because an album is the unit you usually want and tabbing twelve
    # lines in fzf to get one is not a selection, it is data entry.
    if [ "$albums" -eq 1 ]; then
      findsel="-type f \( $SM_FIND_EXPR \) -printf '%h\n'"
    else
      findsel="-type f \( $SM_FIND_EXPR \) -printf '%p\n'"
    fi

    # stderr: --json makes this command's stdout the data, and progress
    # printed to stdout lands inside it.
    note >&2 "reading $(sm_loc_host "$SM_PULL_SOURCE")…"
    if ! sm_loc_sh "$SM_PULL_SOURCE" \
         "cd $(sm_q "$(sm_loc_path "$SM_PULL_SOURCE")") 2>/dev/null || exit 1
          find $(sm_q "$SM_PULL_SUBDIR") $findsel 2>/dev/null | sort -u" \
         > "$remote_list"; then
      rm -f "$remote_list" "$local_list" "$menufile"
      fail "could not read $SM_PULL_SOURCE"
      return 1
    fi

    if [ ! -s "$remote_list" ]; then
      rm -f "$remote_list" "$local_list" "$menufile"
      warn "nothing under $SM_PULL_SUBDIR on $(sm_loc_host "$SM_PULL_SOURCE")"
      return 1
    fi

    # What is already here, so the list can say so rather than making you find
    # out by pulling it again.
    ( cd "$SM_PULL_TARGET" 2>/dev/null \
      && eval "find $(sm_q "$SM_PULL_SUBDIR") $findsel" 2>/dev/null | sort -u ) \
      > "$local_list" || : > "$local_list"

    # Marked and coloured in awk rather than a bash loop: this is six thousand
    # lines, and a loop that spawns nothing still takes seconds to walk them.
    awk -v have="$C_SUCCESS" -v miss="$C_MUTED" -v reset="$C_RESET" \
        -v localfile="$local_list" '
      # FILENAME, not the usual NR == FNR. That idiom is wrong the moment the
      # first file is empty: with no records read from it, NR and FNR stay
      # equal for every line of the *second* file too, so the whole remote
      # listing is swallowed as "already present" and the picker comes up
      # blank. Which is precisely the starting state here — a machine with no
      # music on it yet.
      FILENAME == localfile { present[$0] = 1; next }
      {
        if ($0 in present) printf "%s\t%s●%s %s\n", $0, have, reset, $0
        else               printf "%s\t%s○%s %s\n", $0, miss, reset, $0
      }' "$local_list" "$remote_list" > "$menufile"

    if [ "$as_json" -eq 1 ]; then
      jq -R -s --arg sub "$SM_PULL_SUBDIR" '
        split("\n") | map(select(length > 0) | split("\t")[0])
        | { subdir: $sub, count: length, paths: . }' "$remote_list"
      rm -f "$remote_list" "$local_list" "$menufile"
      return 0
    fi

    local picked
    picked="$(fzf --ansi --multi --delimiter=$'\t' --with-nth=2.. \
                  --prompt='pull> ' \
                  --query="$query" \
                  --header="enter: pull   tab: pick several   ● already here   ○ not yet   [$(wc -l < "$remote_list") items]" \
                  < "$menufile" | cut -f1)" || true

    rm -f "$menufile" "$local_list"

    if [ -z "$picked" ]; then
      rm -f "$remote_list"
      note "nothing selected"
      return 0
    fi

    local listfile n
    listfile="$(mktemp)"
    printf '%s\n' "$picked" | grep -v '^$' > "$listfile"
    n="$(wc -l < "$listfile" | tr -d ' ')"

    if [ "$dry" -eq 1 ]; then
      printf '%swould pull %s item(s) into %s%s\n' "$C_DIM" "$n" "$SM_PULL_TARGET" "$C_RESET"
      cat "$listfile"
      rm -f "$listfile" "$remote_list"
      return 0
    fi

    printf '%s→%s pulling %s item(s) into %s\n' \
      "$C_ACCENT" "$C_RESET" "$n" "$SM_PULL_TARGET"

    if sm_loc_get_many "$SM_PULL_SOURCE" "$listfile" "$SM_PULL_TARGET"; then
      printf '%s✓%s %s item(s) here now\n' "$C_SUCCESS" "$C_RESET" "$n"
      sm_music_log success music-pull "$n item(s)" "$SM_PULL_TARGET"
    else
      fail "pull failed"
      [ -z "$SM_LOC_ERR" ] || printf '%s\n' "$SM_LOC_ERR" \
        | while IFS= read -r whined; do note "  $whined"; done
      sm_music_log fail music-pull "$n item(s)" "$SM_PULL_TARGET"
      rm -f "$listfile" "$remote_list"
      return 1
    fi

    rm -f "$listfile" "$remote_list"
  }

  cmd_music_health() {
    case "''${1:-}" in
      check-all)        shift; cmd_health_all "$@" ;;
      check-songs)      shift; cmd_health_songs "$@" ;;
      check-folders)    shift; cmd_health_folders "$@" ;;
      check-duplicated) shift; cmd_health_duplicated "$@" ;;
      # Given no check, show them all rather than picking one.
      -h|--help|"") help_output music health ;;
      *)
        fail "unknown health check: $1"
        note "check-all, check-songs, check-folders, check-duplicated"
        return 1
        ;;
    esac
  }

  # Every check in turn, reporting only. Not `fix`: each fix changes the
  # library in its own way and is worth its report being read first. Options
  # go to the check they belong to, since each check refuses the others'.
  #
  # Each check runs in a subshell with -e restored. Called behind `||`, bash
  # would switch -e off inside the whole check, and a step that failed would
  # be carried on from instead of ending that check.
  cmd_health_all() {
    local -a songs_args=() dup_args=()
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --deep | --recheck) songs_args+=("$1"); shift ;;
        --limit)
          if [ -z "''${2:-}" ]; then fail "--limit needs a number"; return 1; fi
          songs_args+=("$1" "$2"); shift 2 ;;
        --across-albums) dup_args+=("$1"); shift ;;
        fix) fail "check-all only reports; give one check fix to change anything"; return 1 ;;
        --json) fail "check-all prints three reports; use --json with one check at a time"; return 1 ;;
        *) fail "unknown option: $1"; return 1 ;;
      esac
    done

    local status=0 rc
    set +e
    ( set -e; cmd_health_songs "''${songs_args[@]}" ); rc=$?
    [ "$rc" -eq 0 ] || status=1
    printf '\n'
    ( set -e; cmd_health_folders ); rc=$?
    [ "$rc" -eq 0 ] || status=1
    printf '\n'
    ( set -e; cmd_health_duplicated "''${dup_args[@]}" ); rc=$?
    [ "$rc" -eq 0 ] || status=1
    set -e
    return "$status"
  }

  # --- lists ------------------------------------------------------------------
  #
  # The Deezer account's own lists — loved tracks, playlists, favourite albums
  # — installed into the library and kept installed. The reading is done by a
  # small Python program (music-lists-script.nix) with deezer-py, which logs in
  # with the same ARL deemix uses; the installing is this script's, through
  # `sm music install --rows`, so a list song is checked against the library
  # and filed exactly like one installed by hand.

  # This very script, for the lists program to call back into.
  SM_SELF="$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")"

  sm_lists() {
    local prefix="''${SM_ARTISTS%/}"
    prefix="''${prefix##*/}"
    "$SM_LISTS_PY" "$SM_LISTS_SCRIPT" "$@" \
      --config "$SM_LISTS_CONFIG" --sm "$SM_SELF" --state "$SM_STATE_DIR" \
      --arl "$SM_DEEMIX_DIR/.arl" --artists "$(sm_loc_path "$SM_ARTISTS")" \
      --playlists "$SM_PLAYLISTS" --prefix "$prefix"
  }

  # One record per run that did something, for `matrix log music`. A refused
  # login is logged once a day, not every half hour until someone fixes it.
  sm_lists_log() {
    local summary="$1" rc="$2" marker="$SM_STATE_DIR/music-lists.login-failed" n_new n_failed
    if [ "$rc" -eq 2 ]; then
      if [ -z "$(find "$marker" -mmin -1440 2>/dev/null)" ]; then
        sm_music_log fail music-lists "Deezer refused the login. Run matrix vault create-key deezer and rebuild." ""
        touch "$marker"
      fi
      return 0
    fi
    rm -f "$marker"
    if [ "$rc" -ne 0 ]; then
      sm_music_log fail music-lists "could not read the Deezer lists" ""
      return 0
    fi
    [ -s "$summary" ] || return 0
    n_new="$(jq '.installed | length' "$summary" 2>/dev/null || echo 0)"
    n_failed="$(jq '.failed | length' "$summary" 2>/dev/null || echo 0)"
    if [ "$n_new" -gt 0 ] || [ "$n_failed" -gt 0 ]; then
      sm_music_log success music-lists \
        "$n_new new from the Deezer lists, $n_failed failed, $(jq '.waiting' "$summary") waiting" \
        "$(sm_loc_path "$SM_ARTISTS")"
    fi
  }

  cmd_lists_status() {
    local data user checked title kind songs here failed file
    if ! data="$(sm_lists status 2>/dev/null)"; then
      fail "could not read what the last lists check saw"
      return 1
    fi
    user="$(jq -r '.user' <<< "$data")"
    checked="$(jq -r '.checked' <<< "$data")"
    table_begin "deezer lists''${user:+ of $user}"
    table_columns list kind songs here failed playlist
    table_align l l r r r l
    table_empty "not checked yet — sm music lists sync" warning
    while IFS=$'\t' read -r title kind songs here failed file; do
      [ -n "$title" ] || continue
      table_row "$title" "$kind" "$songs" "$here" "$failed" "$(cell dim "$file")"
    done < <(jq -r '.lists[] | [ .title, .kind, (.songs | tostring), (.here | tostring), (.failed | tostring), .file ] | @tsv' <<< "$data")
    table_end
    [ "$checked" = 0 ] || note "last checked $(relative_time "@$checked")"
  }

  cmd_music_lists() {
    local action="''${1:-status}" as_json=0 summary rc=0
    [ "$#" -eq 0 ] || shift
    case "$action" in
      status) cmd_lists_status ;;
      login) sm_lists login ;;
      sync)
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --json) as_json=1; shift ;;
            *) fail "unknown option: $1"; return 1 ;;
          esac
        done
        sm_music_ready || return 1
        # It writes playlists beside the library and checks that each song
        # is still there, which takes the library being on this machine.
        if sm_loc_remote "$SM_ARTISTS"; then
          fail "the lists are kept on the machine that holds the library, and here that is $SM_ARTISTS"
          return 1
        fi
        summary="$(mktemp)"
        if [ "$as_json" -eq 1 ]; then
          sm_lists sync --json --summary "$summary" || rc=$?
        else
          sm_lists sync --summary "$summary" || rc=$?
        fi
        sm_lists_log "$summary" "$rc"
        rm -f "$summary"
        return "$rc"
        ;;
      -h|--help) help_output music lists ;;
      *)
        fail "unknown lists command: $action"
        note "status, sync, login"
        return 1
        ;;
    esac
  }

  # --- repair -----------------------------------------------------------------
  #
  # The once-over a library gets before a phone is made to match it, and any
  # time after: decode every song, fold the multi-artist folders, drop the
  # duplicate copies, and reinstall what is still broken. Each step is one of
  # the health checks, run in the order where each helps the next. Decoding
  # comes first so the dedupe knows which copy of a song plays and keeps that
  # one; the fold comes before the dedupe because folding is what puts two
  # copies of a song side by side; the reinstall comes last, for what is left.
  cmd_music_repair() {
    local tidy=0 reinstall=0 assume_yes=0 last_step=1
    local -a yes=()

    while [ "$#" -gt 0 ]; do
      case "$1" in
        --tidy) tidy=1; shift ;;
        --reinstall) reinstall=1; shift ;;
        --yes|-y) assume_yes=1; shift ;;
        *) fail "unknown option: $1"; return 1 ;;
      esac
    done
    [ "$assume_yes" -eq 0 ] || yes=(--yes)

    sm_music_ready || return 1
    # Before an hour of decoding, not after it: every reinstall needs the
    # Deezer login.
    if [ "$reinstall" -eq 1 ] && ! sm_lists login; then
      fail "nothing can be reinstalled without the Deezer login; nothing was changed"
      return 1
    fi
    # No lock yet: decoding changes nothing, and links posted to the music
    # room meanwhile need not wait for it. The first step that changes the
    # library takes the lock, and this process keeps it to the end.

    if [ "$tidy" -eq 1 ]; then
      printf '\n%s1. Decoding every song, so the tidy keeps the copies that play%s\n' "$C_BOLD" "$C_RESET"
      cmd_health_songs --deep --json > /dev/null || warn "the decode did not finish; the tidy goes on without it"
      printf '\n%s2. Folders that name several artists%s\n' "$C_BOLD" "$C_RESET"
      cmd_health_folders fix --force "''${yes[@]}" || warn "the folder fold did not finish"
      printf '\n%s3. Songs that are in the library twice%s\n' "$C_BOLD" "$C_RESET"
      cmd_health_duplicated fix "''${yes[@]}" || warn "the duplicate check did not finish"
      last_step=4
    fi

    printf '\n%s%s. Broken songs%s\n' "$C_BOLD" "$last_step" "$C_RESET"
    if [ "$reinstall" -eq 1 ]; then
      cmd_health_songs --deep fix "''${yes[@]}" || warn "the reinstall did not finish"
    else
      cmd_health_songs --deep || true
    fi

    if [ -n "$SM_MIRROR_TARGET" ] && [ "$(sm_mirror_get started)" != true ]; then
      printf '\n'
      note "next, the phone: sm music mirror run --first (scripts/setup-music-repair.sh asks first)"
    fi
  }

  # --- status -----------------------------------------------------------------

  cmd_music_status() {
    local age built count reach loc stats songs updated

    table_begin "sm music"
    table_columns setting value state
    table_align l l l

    if [ -n "$SM_ARTISTS" ]; then
      if sm_loc_ok "$SM_ARTISTS"; then reach="$(cell success "reachable")"; else reach="$(cell error "unreachable")"; fi
      table_row "install to" "$SM_ARTISTS" "$reach"
    else
      table_row "install to" "$(cell error "not configured")" ""
    fi

    if sm_mpd_enabled; then
      if sm_mpd_ok; then
        stats="$(sm_mpd_stats)"
        songs="$(printf '%s' "$stats" | cut -f1)"
        updated="$(printf '%s' "$stats" | cut -f2)"
        table_row "mpd" "$SM_MPD_HOST:$SM_MPD_PORT — $songs songs, updated $(relative_time "@$updated")" \
          "$(cell success "answering")"
      else
        table_row "mpd" "$SM_MPD_HOST:$SM_MPD_PORT" "$(cell error "not answering")"
      fi
    else
      for loc in "''${SM_LIBRARIES[@]}"; do
        [ -n "$loc" ] || continue
        if sm_loc_ok "$loc"; then reach="$(cell success "reachable")"; else reach="$(cell error "unreachable")"; fi
        table_row "library" "$loc" "$reach"
      done
    fi

    age="$(sm_music_index_age)"
    if [ "$age" -lt 0 ]; then
      table_row "index" "$(cell muted "not built")" "$(cell warning "run sm music index")"
    else
      built="$(jq -r '.built' "$SM_INDEX")"
      count="$(jq -r '.count' "$SM_INDEX")"
      if [ "$age" -gt "$SM_INDEX_MAX_AGE" ]; then reach="$(cell warning "stale")"; else reach="$(cell success "fresh")"; fi
      table_row "index" "$count tracks from $(sm_music_index_source), built $(relative_time "$built")" "$reach"
    fi

    table_row "sources" "deezer ($SM_BITRATE), youtube ($SM_YT_FORMAT)" ""
    table_row "staging" "$SM_STAGING" ""
    table_row "deemix config" "$SM_DEEMIX_DIR" ""

    # The phone copy and the Deezer lists, from their state files: a status
    # that asks the phone is `sm music mirror`, and one per list is
    # `sm music lists`.
    if [ -n "$SM_MIRROR_TARGET" ]; then
      local last
      last="$(sm_mirror_get lastRun)"
      if [ "$(sm_mirror_get started)" != true ]; then
        table_row "phone copy" "$SM_MIRROR_TARGET" "$(cell warning "not started")"
      elif [ -n "$last" ]; then
        table_row "phone copy" "$SM_MIRROR_TARGET, last copy $(relative_time "@$last")" "$(cell success "on")"
      else
        table_row "phone copy" "$SM_MIRROR_TARGET" "$(cell success "on")"
      fi
    fi
    if [ "$SM_LISTS_ENABLE" = 1 ]; then
      local checked
      checked="$(jq -r '.checked // 0' "$SM_STATE_DIR/music-lists.json" 2>/dev/null || echo 0)"
      if [ "$checked" != 0 ]; then
        table_row "deezer lists" "checked $(relative_time "@$checked")" "$(cell success "on")"
      else
        table_row "deezer lists" "not checked yet" "$(cell warning "on")"
      fi
    fi
    table_end

    # MPD knows what is in the collection; it does not know where to put a new
    # file. Its `config` command, which would say, is refused over TCP — only a
    # local socket gets an answer — so artistsPath stays a required setting and
    # this says so rather than letting it look redundant.
    if sm_mpd_enabled && [ -z "$SM_ARTISTS" ]; then
      warn "MPD supplies the library index, but not a path to write to"
      note "set services.storage-manager.music.artistsPath as well"
    fi
  }

  # --- dispatch ---------------------------------------------------------------

  sm_music_ready() {
    if [ -z "$SM_ARTISTS" ]; then
      fail "no artists path configured"
      note "set services.storage-manager.music.artistsPath in matrix config <host> storage-manager"
      return 1
    fi
  }

  music_dispatch() {
    case "''${1:-}" in
      search)  shift; cmd_music_search "$@" ;;
      install) shift; cmd_music_install "$@" ;;
      fetch)   shift; cmd_music_fetch "$@" ;;
      index)   shift; cmd_music_index "$@" ;;
      status)  shift; cmd_music_status "$@" ;;
      health)  shift; cmd_music_health "$@" ;;
      pull)    shift; cmd_music_pull "$@" ;;
      mirror)  shift; cmd_music_mirror "$@" ;;
      lists)   shift; cmd_music_lists "$@" ;;
      repair)  shift; cmd_music_repair "$@" ;;
      tidy)
        # Kept as a signpost rather than silently gone, because muscle memory
        # will type it for a while.
        fail "sm music tidy has moved to sm music health check-folders"
        printf 'try: sm music health check-folders\n' >&2
        return 1
        ;;
      # Given no command, show music's own screen rather than failing.
      -h|--help|"") help_output music ;;
      *)
        fail "unknown music command: $1"
        echo >&2
        help_output music >&2
        return 1
        ;;
    esac
  }
''
