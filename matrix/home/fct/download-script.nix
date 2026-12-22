# fct-download — one download handed over by another program (the browser,
# through fct-browser-host), done by aria2c with fct's live progress, one log
# record and a desktop notification at the end.
# Returns the script text; browser.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-download — a download a program handed over, done by aria2c.
  #
  #   fct-download --out <file> [--referer <url>] [--user-agent <text>]
  #                [--cookies <file>] [--from <program>] <url>
  #
  # --out is the whole path the program had picked (the browser has already
  # chosen the folder and a free name). --cookies is a cookie file in the
  # Netscape format, written for this one download: it is deleted when the
  # download ends, whatever happened.
  #
  # aria2c writes to <file>.fct-part and the file only gets its real name when
  # it is complete. That keeps a half-done file from looking finished, and it
  # keeps aria2c out of the browser's way: the browser deletes its own empty
  # <file> and <file>.part when its download is cancelled, which must not hit
  # what aria2c is writing.
  #
  # Run from a transient user unit (systemd-run --user), so closing the
  # browser does not stop the download; the record, the progress file and
  # the notification all come from here.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="download"

  OUT=""
  REFERER=""
  USER_AGENT=""
  COOKIES=""
  FROM="a program"
  URL=""

  usage() {
    printf 'Usage: fct-download --out <file> [--referer <url>] [--user-agent <text>] [--cookies <file>] [--from <program>] <url>\n' >&2
  }

  while [ $# -gt 0 ]; do
    case "$1" in
      --out | --referer | --user-agent | --cookies | --from)
        if [ $# -lt 2 ]; then
          printf 'fct-download: %s needs a value\n' "$1" >&2
          exit 1
        fi
        case "$1" in
          --out) OUT="$2" ;;
          --referer) REFERER="$2" ;;
          --user-agent) USER_AGENT="$2" ;;
          --cookies) COOKIES="$2" ;;
          --from) FROM="$2" ;;
        esac
        shift 2
        ;;
      -h | --help) usage; exit 0 ;;
      -*) printf 'fct-download: unknown option %s\n' "$1" >&2; usage; exit 1 ;;
      *)
        if [ -n "$URL" ]; then
          printf 'fct-download: one address only\n' >&2
          exit 1
        fi
        URL="$1"
        shift
        ;;
    esac
  done

  if [ -z "$URL" ] || [ -z "$OUT" ]; then
    usage
    exit 1
  fi
  OUT="$(fct_abspath "$OUT")"
  DIR="$(dirname -- "$OUT")"
  NAME="$(basename -- "$OUT")"
  PART="$NAME.fct-part"

  # The cookies are this download's alone, and they are a login: they never
  # outlive it. EXIT, after fct's own trap (fct_begin sets that one).
  forget_cookies() {
    if [ -n "$COOKIES" ]; then rm -f -- "$COOKIES" 2>/dev/null || true; fi
  }

  notify() {
    notify-send --app-name=fct "$@" 2>/dev/null || true
  }

  declare -a ARIA=()
  while IFS= read -r line; do ARIA+=("$line"); done < <(fct_aria_common)
  ARIA+=("--dir=$DIR" "--out=$PART")
  if [ -n "$REFERER" ]; then ARIA+=("--referer=$REFERER"); fi
  if [ -n "$USER_AGENT" ]; then ARIA+=("--user-agent=$USER_AGENT"); fi
  if [ -n "$COOKIES" ]; then ARIA+=("--load-cookies=$COOKIES"); fi

  if fct_is_dry_run; then
    forget_cookies
    fct_dry_translated aria2c "''${ARIA[@]}" "$URL"
  fi

  if ! mkdir -p -- "$DIR" 2>/dev/null; then
    forget_cookies
    notify -u critical "Download failed" "$NAME: the folder $DIR cannot be made."
    printf 'fct-download: cannot make %s\n' "$DIR" >&2
    exit 1
  fi

  fct_begin download "$URL" "$OUT" "$NAME"
  # fct_begin's traps, with the cookies forgotten too (on EXIT after
  # fct_cleanup, which reads the exit status).
  trap 'fct_cleanup; forget_cookies' EXIT
  trap 'forget_cookies; fct_signal TERM' TERM
  trap 'forget_cookies; fct_signal HUP' HUP
  trap 'forget_cookies; fct_signal QUIT' QUIT
  # Shown in `fct status` and the bar instead of the address.
  FCT_CURRENT_FILE="$NAME"
  fct_state_write running

  set +e
  fct_run_aria2 "''${ARIA[@]}" "$URL"
  RC=$?
  set -e
  forget_cookies

  if [ "$RC" -ne 0 ]; then
    rm -f -- "$DIR/$PART" "$DIR/$PART.aria2" 2>/dev/null || true
    fct_finish_fail "Downloading $NAME from $URL (handed over by $FROM) failed; aria2c exited $RC."
    notify -u critical "Download failed" "$NAME could not be downloaded (aria2c exited $RC). Start it again in the browser within 10 minutes and the browser downloads it itself."
    exit "$RC"
  fi

  # The browser may have left its empty placeholder at the name; anything
  # with content there is someone else's file, so this one takes the next
  # free name ("file (1).zip"), as the browser itself would.
  FINAL="$OUT"
  if [ -s "$FINAL" ]; then
    stem="$NAME"
    ext=""
    case "$NAME" in
      ?*.*) stem="''${NAME%.*}"; ext=".''${NAME##*.}" ;;
    esac
    n=1
    while [ -e "$DIR/$stem ($n)$ext" ]; do n=$((n + 1)); done
    FINAL="$DIR/$stem ($n)$ext"
  fi
  mv -f -- "$DIR/$PART" "$FINAL"
  rm -f -- "$DIR/$PART.aria2" 2>/dev/null || true

  SIZE="$(stat -c %s -- "$FINAL" 2>/dev/null || echo 0)"
  FCT_TARGET="$FINAL"
  fct_finish_ok 1 "$SIZE"
  notify "Downloaded" "$(basename -- "$FINAL") is in $DIR"
''
