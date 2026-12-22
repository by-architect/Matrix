# fct's shared shell library: the log record and the live progress file
# that every fct-* wrapper writes. Returns the script text; lib.nix adds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct shared library
  #
  # Concatenated into every fct-* wrapper by lib.nix (which injects FCT_HOST
  # just above this point). Not a sourced file — see lib.nix for why. Nothing
  # here runs on its own; wrappers call fct_begin, then either fct_finish_ok or
  # fct_finish_fail.
  #
  # Two outputs, deliberately separate:
  #   history  — one log_output line per operation into the journal via
  #              systemd-cat, tagged matrix-fct, read by `matrix log file`
  #   live     — one JSON file per running operation under $FCT_STATE_DIR on
  #              tmpfs, deleted when the operation ends, read by `matrix status`
  #              and by quickshell
  # ---------------------------------------------------------------------------

  FCT_STATE_DIR="''${XDG_RUNTIME_DIR:-/tmp}/matrix/fct"

  FCT_ID=""
  FCT_PID=$$
  FCT_SERVICE="fct"
  FCT_NAME=""
  FCT_SOURCE=""
  FCT_TARGET=""
  FCT_STARTED=""
  FCT_STATE_FILE=""
  FCT_STATS_FILE=""
  FCT_DONE=0
  FCT_SIGNAL=""

  FCT_PERCENT=0
  FCT_BYTES_DONE=0
  FCT_BYTES_TOTAL=0
  FCT_RATE=""
  FCT_ETA=""
  FCT_CURRENT_FILE=""
  FCT_LAST_TICK=0

  # Inputs and outputs of fct_shape (below), declared here so every wrapper has
  # them defined even when it never calls it.
  declare -a SHAPE_SOURCES=()
  declare -a SHAPE_SRC_ARGS=()
  SHAPE_DEST=""
  SHAPE_DST_ARG=""
  SHAPE_TARGET_DIR=""
  SHAPE_NO_TARGET_DIR=0
  SHAPE_PARENTS=0

  # --- logging ---------------------------------------------------------------

  # One JSONL line. The envelope is byte-for-byte the same shape as sync_event
  # in modules/home-manager/services/rsync/default.nix:167, which is what lets
  # `matrix`'s existing format_log_line render these events with no changes.
  # `exception` is always a plain-English sentence, never a bare exit code.
  fct_log() {
    local status="$1" files="''${2:-null}" bytes="''${3:-null}" exception="''${4:-}"

    # fct wrappers are interactive shell functions, not services, so there is
    # no unit for systemd to capture stdout from. log_output --journal writes the
    # entry itself, so these land in the same journal as every service, with the
    # same fields, under the tag below. Never a file: the journal is the log.
    #
    # The tag is overridable so the smoke tests can write somewhere `matrix log`
    # does not read. They exercise real wrappers, so their events are real
    # journal records — without this they accumulate in the live log forever,
    # under a fake host name, indistinguishable from real activity.
    #
    # FCT_SERVICE is the command (cp, mv, rm, curl...), which is what the
    # record's `command` field is for; the service is fct itself.
    log_output --journal --tag "$FCT_LOG_TAG" \
      --host "$FCT_HOST" \
      --service fct \
      --command "$FCT_SERVICE" \
      --status "$status" \
      --name "$FCT_NAME" \
      --source "$FCT_SOURCE" \
      --target "$FCT_TARGET" \
      --total "$([ "$files" != "null" ] && printf '%s' "$files" || true)" \
      --size "$([ "$bytes" != "null" ] && printf '%s' "$bytes" || true)" \
      --log "$exception" 2>/dev/null || true
  }

  # --- live state ------------------------------------------------------------

  # Written via tmp+rename so a reader (quickshell polls these) can never
  # observe a half-written file.
  fct_state_write() {
    local status="$1"
    [ -n "$FCT_STATE_FILE" ] || return 0
    jq -nc \
      --arg id "$FCT_ID" \
      --argjson pid "$FCT_PID" \
      --arg command "$FCT_SERVICE" \
      --arg status "$status" \
      --argjson percent "''${FCT_PERCENT:-0}" \
      --argjson bytes_done "''${FCT_BYTES_DONE:-0}" \
      --argjson bytes_total "''${FCT_BYTES_TOTAL:-0}" \
      --arg rate "$FCT_RATE" \
      --arg eta "$FCT_ETA" \
      --arg current_file "$FCT_CURRENT_FILE" \
      --arg source "$FCT_SOURCE" \
      --arg target "$FCT_TARGET" \
      --arg started "$FCT_STARTED" \
      '{id:$id, pid:$pid, command:$command, status:$status, percent:$percent,
        bytes_done:$bytes_done, bytes_total:$bytes_total, rate:$rate, eta:$eta,
        current_file:$current_file, source:$source, target:$target,
        started:$started}' \
      > "$FCT_STATE_FILE.tmp" 2>/dev/null && mv -f "$FCT_STATE_FILE.tmp" "$FCT_STATE_FILE" 2>/dev/null || true
  }

  # Rate-limited state write, called from the progress parsers on every tick.
  # EPOCHREALTIME is a bash builtin (no fork) but honours LC_NUMERIC, so it can
  # come back with a decimal comma on a tr_TR/de_DE style locale — normalise
  # before slicing it apart.
  fct_state_tick() {
    local raw="''${EPOCHREALTIME:-0}"
    raw="''${raw/,/.}"
    local secs="''${raw%%.*}" frac="''${raw#*.}000"
    local now=$(( secs * 1000 + 10#''${frac:0:3} ))
    if [ $(( now - FCT_LAST_TICK )) -lt 250 ]; then
      return 0
    fi
    FCT_LAST_TICK="$now"
    fct_state_write running
  }

  fct_state_clear() {
    [ -n "$FCT_STATE_FILE" ] || return 0
    rm -f "$FCT_STATE_FILE" "$FCT_STATE_FILE.tmp" 2>/dev/null || true
  }

  # --- lifecycle -------------------------------------------------------------

  fct_begin() {
    FCT_SERVICE="$1"
    FCT_SOURCE="''${2:-}"
    FCT_TARGET="''${3:-}"
    FCT_NAME="''${4:-$(basename -- "''${FCT_SOURCE:-$FCT_SERVICE}" 2>/dev/null || echo "$FCT_SERVICE")}"
    FCT_STARTED="$(date -Iseconds)"
    FCT_ID="$(printf '%s-%s' "$FCT_SERVICE" "$$")"

    mkdir -p "$FCT_STATE_DIR" 2>/dev/null || true
    if [ -d "$FCT_STATE_DIR" ]; then
      FCT_STATE_FILE="$FCT_STATE_DIR/$FCT_ID.json"
    fi
    if [ -n "$FCT_STATS_FILE" ]; then
      rm -f "$FCT_STATS_FILE" 2>/dev/null || true
    fi
    FCT_STATS_FILE="$(mktemp -t fct-stats.XXXXXX)"
    FCT_DONE=0
    FCT_PERCENT=0
    FCT_BYTES_DONE=0
    FCT_BYTES_TOTAL=0
    FCT_LAST_TICK=0

    # TERM/HUP/QUIT are trapped so the record can name them; see fct_signal.
    # INT deliberately is not: bash lets the script run on after Ctrl+C, so the
    # wrapper reaches fct_finish_fail and reports what the tool itself said
    # ("rsync exited 20"), which is more use than "stopped by SIGINT".
    trap 'fct_signal TERM' TERM
    trap 'fct_signal HUP' HUP
    trap 'fct_signal QUIT' QUIT
    trap fct_cleanup EXIT
    fct_log started
    fct_state_write running
  }

  # The live state file and the stats scratch file, dropped on every exit path
  # — a killed copy must not leave a phantom 43% row in `matrix status` forever.
  fct_cleanup_files() {
    fct_state_clear
    if [ -n "$FCT_STATS_FILE" ]; then
      rm -f "$FCT_STATS_FILE" 2>/dev/null || true
    fi
  }

  # Killed by a signal.
  #
  # This exists because bash runs the EXIT trap BEFORE it applies the 128+N
  # status of a fatal signal, so `$?` inside fct_cleanup is the status of the
  # last command that finished — 0, more often than not. That produced the
  # worst kind of record: "Interrupted before completion (exit code 0)", which
  # claims failure while reporting success and says nothing about what killed
  # it. A SIGTERM'd copy and a SIGHUP'd one were indistinguishable, and both
  # looked like a wrapper bug rather than the machine taking the process away.
  #
  # So the signal is caught, named in the record, and then re-raised with its
  # default disposition. Re-raising rather than `exit`ing is what makes the
  # wrapper's own exit status the conventional 128+N, which is what the calling
  # shell — and anything reading $? after it — expects from a killed process.
  fct_signal() {
    FCT_SIGNAL="$1"
    if [ "$FCT_DONE" -eq 0 ]; then
      FCT_DONE=1
      fct_log fail null null "Stopped by SIG$1 before completion."
    fi
    fct_cleanup_files
    trap - "$1" EXIT
    kill -s "$1" "$$"
  }

  # Fires on every ordinary exit path. FCT_DONE is set by fct_finish_ok/fail
  # and by fct_signal, so this only speaks up when the wrapper exited without
  # reporting anything at all.
  fct_cleanup() {
    local code=$?
    if [ "$FCT_DONE" -eq 0 ]; then
      if [ "$code" -eq 0 ]; then
        # Exited successfully without calling either finish function. Not an
        # interrupted transfer — a path through the wrapper that forgot to
        # report, which is a bug in the wrapper rather than in the operation.
        fct_log fail null null "Ended without reporting a result; this is an fct bug, not a failed transfer."
      else
        fct_log fail null null "Interrupted before completion (exit code $code)."
      fi
    fi
    fct_cleanup_files
    return 0
  }

  fct_finish_ok() {
    FCT_DONE=1
    fct_log success "''${1:-null}" "''${2:-null}"
    fct_state_clear
  }

  fct_finish_fail() {
    FCT_DONE=1
    fct_log fail null null "$1"
    fct_state_clear
  }

  # --- dry run ---------------------------------------------------------------
  #
  # FCT_DRY_RUN=1 makes every wrapper print the command it resolved to and exit
  # without touching anything. This is how the option-translation tables are
  # tested (tests/matrix-fct-smoke-test.sh) without needing real files, real
  # network, or a real filesystem boundary.

  fct_is_dry_run() {
    [ -n "''${FCT_DRY_RUN:-}" ]
  }

  fct_dry_translated() {
    printf 'TRANSLATED: %s\n' "$*"
    exit 0
  }

  fct_dry_fallback() {
    printf 'FALLBACK: %s\n' "$*"
    exit 0
  }

  # Run the real binary this wrapper stands in for, because the request could
  # not be expressed in the replacement tool. Still logged — an unconvertible
  # operation is exactly as interesting to the history as a converted one.
  fct_fallback() {
    local reason="$1"
    shift
    if fct_is_dry_run; then
      fct_dry_fallback "$*"
    fi
    fct_begin "$FCT_SERVICE" "$FCT_SOURCE" "$FCT_TARGET" "$FCT_NAME"
    set +e
    command "$@"
    local rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
      fct_finish_ok
    else
      fct_finish_fail "Ran the original $FCT_SERVICE because $reason, and it exited $rc."
    fi
    exit "$rc"
  }

  # --- progress parsers ------------------------------------------------------

  # Progress meters (rsync's, aria2c's, git's alike) redraw one line by ending
  # each update with a carriage return rather than a newline, so the whole
  # stream has to be turned into ordinary lines before anything can read it.
  #
  # stdbuf -o0 is not optional. tr uses stdio, which block-buffers as soon as
  # its output is a pipe, so a plain `tr` sits on several kilobytes of progress
  # updates and releases them in one burst — measured on a rate-limited 100MB
  # copy, every tick arrived within 10ms of the transfer FINISHING, which made
  # the live progress file a permanent 0%. Unbuffered, the same run reports once
  # a second, as intended.
  fct_cr_to_nl() {
    stdbuf -o0 tr '\r' '\n'
  }

  # Consumes rsync output that has already had \r turned into \n. Three line
  # shapes are recognised and swallowed; everything else is passed through to
  # the terminal untouched.
  #
  #   "FCTFILE <path>"                     from --out-format='FCTFILE %f'
  #   "  1,234,567  45%  12MB/s  0:00:38"  from --info=progress2
  #   "Number of regular files transferred: 12" / "Total transferred file size: N"
  #                                        from --stats
  #
  # --info=progress2 reports the AGGREGATE percentage across the whole transfer
  # (plain --progress is per-file and useless here), which is the same number
  # Nautilus shows. rsync never tells us the total size directly, but since the
  # percentage is aggregate, total = done * 100 / percent.
  fct_progress_rsync() {
    local line pct
    local -a f
    local stats_files="" stats_bytes=""

    while IFS= read -r line; do
      case "$line" in
        "FCTFILE "*)
          FCT_CURRENT_FILE="''${line#FCTFILE }"
          if [ "''${FCT_VERBOSE:-0}" = 1 ]; then
            printf '%s\n' "$FCT_CURRENT_FILE"
          fi
          continue
          ;;
        "Number of regular files transferred: "*)
          stats_files="''${line##*: }"
          stats_files="''${stats_files//[^0-9]/}"
          continue
          ;;
        "Total transferred file size: "*)
          stats_bytes="''${line##*: }"
          stats_bytes="''${stats_bytes//[^0-9]/}"
          continue
          ;;
      esac

      read -r -a f <<< "$line"
      if [ "''${#f[@]}" -ge 2 ] && [ "''${f[1]}" != "''${f[1]%\%}" ]; then
        pct="''${f[1]%\%}"
        case "$pct" in
          ''' | *[!0-9]*) ;;
          *)
            FCT_PERCENT="$pct"
            FCT_BYTES_DONE="''${f[0]//[^0-9]/}"
            FCT_BYTES_DONE="''${FCT_BYTES_DONE:-0}"
            if [ "''${#f[@]}" -ge 3 ]; then FCT_RATE="''${f[2]}"; fi
            if [ "''${#f[@]}" -ge 4 ]; then FCT_ETA="''${f[3]}"; fi
            if [ "$pct" -gt 0 ]; then
              FCT_BYTES_TOTAL=$(( FCT_BYTES_DONE * 100 / pct ))
            fi
            fct_state_tick
            continue
            ;;
        esac
      fi

      printf '%s\n' "$line"
    done

    # The parser runs in a pipeline, i.e. a subshell — these totals cannot be
    # assigned back to the caller's variables, so hand them over via a file.
    printf '%s %s\n' "''${stats_files:-0}" "''${stats_bytes:-0}" > "$FCT_STATS_FILE"
  }

  # aria2c's console ticker:
  #   [#8a5b3c 12MiB/48MiB(25%) CN:8 DL:5.2MiB ETA:6s]
  fct_progress_aria2() {
    local line word pct
    while IFS= read -r line; do
      case "$line" in
        "["*"("*"%)"*)
          for word in $line; do
            case "$word" in
              *"("*"%)"*)
                pct="''${word#*\(}"
                pct="''${pct%%\%\)*}"
                case "$pct" in
                  ''' | *[!0-9]*) ;;
                  *) FCT_PERCENT="$pct" ;;
                esac
                ;;
              "DL:"*) FCT_RATE="''${word#DL:}"; FCT_RATE="''${FCT_RATE%]}" ;;
              "ETA:"*) FCT_ETA="''${word#ETA:}"; FCT_ETA="''${FCT_ETA%]}" ;;
            esac
          done
          fct_state_tick
          ;;
        *) printf '%s\n' "$line" ;;
      esac
    done
  }

  # git's transfer chatter:
  #   Receiving objects:  43% (430/1000), 12.4 MiB | 5.2 MiB/s
  #   Resolving deltas:  87% (100/115)
  # The phase name is reported as current_file rather than being folded into a
  # single fake percentage — a clone that says "Resolving deltas 87%" is telling
  # the truth, whereas rescaling it into an invented overall number would not.
  fct_progress_git() {
    local line pct
    while IFS= read -r line; do
      case "$line" in
        *"objects:"*%* | *"deltas:"*%*)
          pct="''${line#*: }"
          pct="''${pct%%\%*}"
          pct="''${pct// /}"
          case "$pct" in
            ''' | *[!0-9]*) ;;
            *)
              FCT_PERCENT="$pct"
              FCT_CURRENT_FILE="''${line%%:*}"
              fct_state_tick
              ;;
          esac
          printf '%s\n' "$line"
          ;;
        *) printf '%s\n' "$line" ;;
      esac
    done
  }

  # --- misc ------------------------------------------------------------------

  # Percent-encode for .trashinfo Path= (FreeDesktop trash spec). jq's @uri is
  # UTF-8 correct, unlike a byte loop with printf %02X; the spec keeps path
  # separators literal, so put those back afterwards.
  fct_urlencode() {
    jq -rn --arg s "$1" '$s|@uri' | sed 's|%2F|/|g'
  }

  # Device id of a path, or of its nearest existing parent when the path itself
  # does not exist yet (a copy target usually doesn't). Used to decide whether a
  # move is a rename or a real transfer.
  fct_device_of() {
    local p="$1"
    while [ -n "$p" ] && [ ! -e "$p" ]; do
      local parent
      parent="$(dirname -- "$p")"
      [ "$parent" = "$p" ] && break
      p="$parent"
    done
    stat -c %d -- "$p" 2>/dev/null || echo "unknown"
  }

  fct_abspath() {
    local p="$1"
    case "$p" in
      /*) ;;
      *) p="$PWD/$p" ;;
    esac
    printf '%s\n' "$p"
  }

  declare -a FCT_ARGV=()

  # Split bundled short options so the parsers only ever see one at a time:
  # `-fsSL` becomes `-f -s -S -L`, and `-ofile.iso` becomes `-o file.iso`.
  # $1 lists the option letters that take a value; everything from such a letter
  # to the end of that word is its value, which is exactly how getopt-style
  # bundling works and why `-so out` and `-s -o out` mean the same thing.
  #
  # $2 is a space-separated list of whole tokens to pass through untouched, for
  # wget's multi-letter short options (-nc, -nv, -np ...) which are single
  # options rather than bundles and must not be split.
  #
  # Result lands in FCT_ARGV. curl and wget both rely on this — `curl -fsSL url
  # -o file` and `wget -qO- url` are far too common to get wrong.
  fct_expand_shorts() {
    local with_arg="$1" literals=" $2 "
    shift 2
    local a c i end=0
    FCT_ARGV=()
    for a in "$@"; do
      if [ "$end" = 1 ]; then
        FCT_ARGV+=("$a")
        continue
      fi
      if [ "''${literals#*" $a "}" != "$literals" ]; then
        FCT_ARGV+=("$a")
        continue
      fi
      case "$a" in
        --) end=1; FCT_ARGV+=("$a") ;;
        --*) FCT_ARGV+=("$a") ;;
        -) FCT_ARGV+=("$a") ;;
        -*)
          i=1
          while [ "$i" -lt "''${#a}" ]; do
            c="''${a:$i:1}"
            FCT_ARGV+=("-$c")
            if [ "''${with_arg#*"$c"}" != "$with_arg" ]; then
              if [ "$((i + 1))" -lt "''${#a}" ]; then
                FCT_ARGV+=("''${a:$((i + 1))}")
              fi
              break
            fi
            i=$((i + 1))
          done
          ;;
        *) FCT_ARGV+=("$a") ;;
      esac
    done
  }

  # How many connections aria2c opens per file. The whole point of routing
  # downloads through aria2c is that it splits a file into ranges and fetches
  # them at once, which a single-stream curl or wget cannot do.
  FCT_ARIA_CONNECTIONS="''${FCT_ARIA_CONNECTIONS:-8}"

  # Flags every fct-issued aria2c run shares.
  #   --auto-file-renaming=false + --allow-overwrite=true reproduce what curl -o
  #   and wget -O do (overwrite in place); aria2c's own default is to invent
  #   file.1, file.2 instead, which would astonish anyone typing curl.
  fct_aria_common() {
    printf '%s\n' \
      "--max-connection-per-server=$FCT_ARIA_CONNECTIONS" \
      "--split=$FCT_ARIA_CONNECTIONS" \
      "--min-split-size=1M" \
      "--continue=true" \
      "--auto-file-renaming=false" \
      "--allow-overwrite=true" \
      "--summary-interval=1" \
      "--console-log-level=warn"
  }

  # aria2c's own exit status. Leaves errexit as the caller had it: the
  # wrappers call this between `set +e` and `set -e` to read the status, and
  # switching errexit back on in here made a failed download stop the wrapper
  # at the return, before it could write why (the record said "Interrupted").
  fct_run_aria2() {
    local rc=0
    aria2c "$@" 2>&1 | fct_cr_to_nl | fct_progress_aria2 || rc="''${PIPESTATUS[0]}"
    return "$rc"
  }

  # A magnet link or a .torrent is the one case where the replacement tool is
  # strictly better than what was typed: aria2c speaks BitTorrent natively and
  # curl/wget cannot at all.
  fct_is_torrent() {
    case "$1" in
      magnet:*) return 0 ;;
      *.torrent) return 0 ;;
      *) return 1 ;;
    esac
  }

  fct_strip_slash() {
    local p="$1"
    while [ "''${#p}" -gt 1 ] && [ "''${p%/}" != "$p" ]; do p="''${p%/}"; done
    printf '%s\n' "$p"
  }

  # Translate cp/mv operand shapes into rsync source/destination arguments.
  #
  # This is the part that most easily goes wrong, so cp and mv share exactly one
  # copy of it. `cp -r a b` creates b/a when b already exists, but makes b itself
  # a copy of a when it does not. rsync spells those two outcomes as
  # `rsync -r a b/` and `rsync -r a/ b/` — a trailing slash on the SOURCE is what
  # flips the meaning. And because a trailing slash on a cp/mv source means
  # nothing (`cp -r a/ b` still produces b/a), every source must be stripped of
  # one before it reaches rsync; otherwise an ordinary `cp -r dir/ dest/` would
  # splatter dir's contents into dest instead of placing dir inside it.
  #
  # In:  SHAPE_SOURCES[] SHAPE_DEST SHAPE_TARGET_DIR SHAPE_NO_TARGET_DIR SHAPE_PARENTS
  # Out: SHAPE_SRC_ARGS[] SHAPE_DST_ARG
  fct_shape() {
    local s
    SHAPE_SRC_ARGS=()
    SHAPE_DST_ARG=""

    if [ "''${SHAPE_NO_TARGET_DIR:-0}" = 1 ]; then
      # -T: never treat the destination as a directory to move/copy into.
      s="$(fct_strip_slash "''${SHAPE_SOURCES[0]}")"
      if [ -d "$s" ]; then
        SHAPE_SRC_ARGS=("$s/")
        SHAPE_DST_ARG="$(fct_strip_slash "$SHAPE_DEST")/"
      else
        SHAPE_SRC_ARGS=("$s")
        SHAPE_DST_ARG="$SHAPE_DEST"
      fi
    elif [ -d "$SHAPE_DEST" ] || [ -n "''${SHAPE_TARGET_DIR:-}" ] || [ "''${#SHAPE_SOURCES[@]}" -gt 1 ]; then
      # Into an existing (or explicitly declared) directory.
      for s in "''${SHAPE_SOURCES[@]}"; do
        if [ "''${SHAPE_PARENTS:-0}" = 1 ]; then
          SHAPE_SRC_ARGS+=("$s")
        else
          SHAPE_SRC_ARGS+=("$(fct_strip_slash "$s")")
        fi
      done
      SHAPE_DST_ARG="$(fct_strip_slash "$SHAPE_DEST")/"
    else
      # Single source, destination does not exist yet.
      s="$(fct_strip_slash "''${SHAPE_SOURCES[0]}")"
      if [ -d "$s" ]; then
        SHAPE_SRC_ARGS=("$s/")
        SHAPE_DST_ARG="$(fct_strip_slash "$SHAPE_DEST")/"
      else
        SHAPE_SRC_ARGS=("$s")
        SHAPE_DST_ARG="$SHAPE_DEST"
      fi
    fi
  }
''
