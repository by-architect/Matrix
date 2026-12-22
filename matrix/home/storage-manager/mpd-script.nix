# mpd-script — the MPD client `sm music` uses when music.mpd is enabled.
# MPD has already read every tag, so it tells what you own better than file
# paths do. It talks to MPD over TCP directly, with no mpc.
# Returns bash functions; default.nix adds them to `sm` (extraLibs).
{ ... }:

''

  # --- protocol ---------------------------------------------------------------

  # Run one MPD command and print its raw reply.
  #
  # "close" is sent straight after, so MPD hangs up once it has answered and
  # `cat` sees a real EOF; without it the read would block until the timeout
  # every single call.
  #
  # The whole exchange runs inside `timeout bash -c` because /dev/tcp is a bash
  # redirect, not a process, and nothing else can put a clock on it — an MPD
  # that accepts the connection and then says nothing would otherwise hang the
  # search that triggered it.
  sm_mpd_cmd() {
    local command="$1"
    # The script is single-quoted on purpose: the host, port, password and
    # command are passed as positional arguments so that a password or a path
    # containing a quote cannot end up being parsed as shell.
    # shellcheck disable=SC2016
    timeout "$SM_MPD_TIMEOUT" bash -c '
      exec 3<>/dev/tcp/"$0"/"$1" || exit 1
      read -r greeting <&3 || exit 1
      case "$greeting" in "OK MPD"*) ;; *) exit 1 ;; esac
      if [ -n "$2" ]; then
        printf "password %s\n" "$2" >&3
        # The reply to `password` has to be consumed here. Left in the stream,
        # its "OK" is the first line the loop below sees, and every command
        # would return nothing at all while looking like it succeeded.
        read -r reply <&3 || exit 1
        case "$reply" in OK) ;; *) exit 1 ;; esac
      fi
      printf "%s\n" "$3" >&3
      while IFS= read -r line <&3; do
        case "$line" in
          OK) exit 0 ;;
          ACK*) exit 3 ;;
          *) printf "%s\n" "$line" ;;
        esac
      done
      exit 4
    ' "$SM_MPD_HOST" "$SM_MPD_PORT" "$SM_MPD_PASSWORD" "$command" 2>/dev/null
  }

  sm_mpd_enabled() { [ "$SM_MPD_ENABLE" = "1" ]; }

  # Is MPD there and answering? Cached for the run: status, the index build and
  # the post-install update would otherwise each pay for their own probe.
  SM_MPD_UP=""
  sm_mpd_ok() {
    sm_mpd_enabled || return 1
    if [ -z "$SM_MPD_UP" ]; then
      # The exit status, not the output: a successful `ping` produces only the
      # OK line, which sm_mpd_cmd consumes as the terminator.
      if sm_mpd_cmd "ping" >/dev/null 2>&1; then SM_MPD_UP=yes; else SM_MPD_UP=no; fi
    fi
    [ "$SM_MPD_UP" = "yes" ]
  }

  # --- reading the library ----------------------------------------------------

  # listallinfo, flattened to one TSV line per song.
  #
  # awk rather than jq: listallinfo is line-oriented and 3400 songs is ~30k
  # lines, which awk walks in one pass while jq would spend the whole time
  # rebuilding an array. jq gets the flat result and does the part it is good
  # at.
  sm_mpd_songs() {
    local raw
    # Captured before parsing, so an incomplete reply fails here rather than
    # being quietly turned into a short library.
    raw="$(sm_mpd_cmd "listallinfo")" || return 1
    printf '%s\n' "$raw" | awk -F': ' '
      function flush() {
        if (f != "") printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n",
          f, artist, albumartist, album, title, dur, fmt, lm
        f = ""; artist = ""; albumartist = ""; album = ""
        title = ""; dur = ""; fmt = ""; lm = ""
      }
      /^file: /          { flush(); f = substr($0, 7); next }
      /^directory: /     { flush(); next }
      f == ""            { next }
      /^Artist: /        { artist = substr($0, 9); next }
      /^AlbumArtist: /   { albumartist = substr($0, 14); next }
      /^Album: /         { album = substr($0, 8); next }
      /^Title: /         { title = substr($0, 8); next }
      /^duration: /      { dur = substr($0, 11); next }
      /^Format: /        { fmt = substr($0, 9); next }
      /^Last-Modified: / { lm = substr($0, 16); next }
      END { flush() }
    '
  }

  # What MPD says about itself, for `sm music status`.
  sm_mpd_stats() {
    local raw
    raw="$(sm_mpd_cmd "stats")" || return 1
    printf '%s\n' "$raw" | awk -F': ' '
      /^songs: /    { songs = $2 }
      /^db_update: /{ upd = $2 }
      END { printf "%s\t%s\n", (songs == "" ? "0" : songs), (upd == "" ? "0" : upd) }
    '
  }

  # --- the path prefix --------------------------------------------------------
  #
  # MPD reports paths relative to its own music_directory, and this tool writes
  # to `artistsPath`. Those are usually not the same directory: MPD is pointed
  # at /storage/…/Music and the artist tree is /storage/…/Music/Artists, so
  # every path MPD returns starts with an extra "Artists/".
  #
  # music_directory cannot simply be asked for — MPD's `config` command is
  # refused over TCP, only a local socket gets an answer — so the prefix is
  # worked out from the two things that *are* known: the last component of
  # artistsPath, and whether MPD's paths actually start with it.
  #
  # `music.mpd.stripPrefix` overrides this for a layout it cannot guess.
  sm_mpd_prefix() {
    local songs="$1" base first_component

    if [ -n "$SM_MPD_STRIP" ]; then
      printf '%s' "$SM_MPD_STRIP"
      return 0
    fi

    base="$(sm_loc_path "$SM_ARTISTS")"
    base="''${base##*/}"
    [ -n "$base" ] || return 0

    first_component="$(printf '%s' "$songs" | head -1 | cut -f1)"
    first_component="''${first_component%%/*}"

    if [ "$first_component" = "$base" ]; then
      printf '%s' "$base"
    fi
  }
''
