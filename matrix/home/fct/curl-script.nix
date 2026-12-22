# fct-curl — a curl that only downloads a file goes through aria2c
# (several connections); anything else runs the real curl.
# Returns the script text; download.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-curl — curl, executed by aria2c across several connections at once, but
  # only when the request is actually a download.
  #
  # This is the wrapper with the hardest limit in fct, and it is worth being
  # blunt about why. aria2c cannot write to standard output. That single fact
  # rules out the most common thing curl is used for:
  #
  #     curl -s https://api.example/thing | jq .
  #     curl -fsSL https://example/install.sh | sh
  #
  # There is no translation for those, so anything that does not name an output
  # FILE goes straight to the real curl. So does anything that is not a plain
  # GET — aria2c has no -X, --data, --form, --upload-file or --head. The gate
  # below is deliberately conservative: when in doubt, run curl.
  #
  # Two behaviours differ on purpose, both benign for a download-to-file:
  #   * aria2c always follows redirects, so -L is a no-op rather than a
  #     fallback trigger. Without it curl would save a redirect stub, which is
  #     never what someone downloading a file wanted.
  #   * exit codes on failure are aria2c's, not curl's.
  #
  # Multiple URLs always fall back, because a list of URLs means "fetch each of
  # these" to curl but "these are mirrors of one file" to aria2c — quietly
  # downloading one file instead of five would be a data-loss-shaped bug.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="curl"

  declare -a ORIGINAL=("$@")
  declare -a URLS=()
  declare -a ARIA=()
  OUTFILE=""
  REMOTE_NAME=0
  OUTPUT_DIR=""
  QUIET=0
  END_OF_OPTS=0

  bail() {
    fct_fallback "$1" curl "''${ORIGINAL[@]}"
  }

  need_arg() {
    if [ "$1" -lt 2 ]; then
      bail "curl $2 needs an argument"
    fi
  }

  # Bundled short options are expanded first, so the loop below only ever sees
  # one option per word. Letters listed here swallow the rest of their word (or
  # the next word) as a value.
  fct_expand_shorts "oHuAebCxXdFTwKrmEY" "" "$@"
  set -- "''${FCT_ARGV[@]}"

  while [ $# -gt 0 ]; do
    arg="$1"

    if [ "$END_OF_OPTS" = 1 ]; then
      URLS+=("$arg"); shift; continue
    fi

    case "$arg" in
      --) END_OF_OPTS=1; shift; continue ;;

      -o | --output)
        need_arg $# "$arg"; shift; OUTFILE="$1" ;;
      --output=*) OUTFILE="''${arg#--output=}" ;;
      -O | --remote-name) REMOTE_NAME=1 ;;
      --output-dir)
        need_arg $# "$arg"; shift; OUTPUT_DIR="$1" ;;
      --output-dir=*) OUTPUT_DIR="''${arg#--output-dir=}" ;;

      -L | --location) : ;;  # aria2c always follows redirects
      -s | --silent) QUIET=1 ;;
      -S | --show-error | -v | --verbose | -# | --progress-bar | --no-progress-meter) : ;;
      -f | --fail) : ;;      # aria2c fails on 4xx/5xx by default
      --create-dirs) : ;;    # aria2c creates --dir for you
      -g | --globoff) : ;;

      -H | --header)
        need_arg $# "$arg"; shift; ARIA+=("--header=$1") ;;
      --header=*) ARIA+=("--header=''${arg#--header=}") ;;

      -u | --user)
        need_arg $# "$arg"; shift
        ARIA+=("--http-user=''${1%%:*}")
        case "$1" in *:*) ARIA+=("--http-passwd=''${1#*:}") ;; esac
        ;;

      -A | --user-agent)
        need_arg $# "$arg"; shift; ARIA+=("--user-agent=$1") ;;
      --user-agent=*) ARIA+=("--user-agent=''${arg#--user-agent=}") ;;

      -e | --referer)
        need_arg $# "$arg"; shift; ARIA+=("--referer=$1") ;;

      -b | --cookie)
        need_arg $# "$arg"; shift
        # curl treats an argument containing '=' as literal cookie data and
        # anything else as a file to read cookies from.
        case "$1" in
          *=*) ARIA+=("--header=Cookie: $1") ;;
          *) ARIA+=("--load-cookies=$1") ;;
        esac
        ;;

      -k | --insecure) ARIA+=("--check-certificate=false") ;;
      -J | --remote-header-name) ARIA+=("--content-disposition=true") ;;
      --compressed) ARIA+=("--http-accept-gzip=true") ;;

      -C | --continue-at)
        need_arg $# "$arg"; shift
        if [ "$1" != "-" ]; then
          bail "curl -C with a byte offset has no aria2c equivalent"
        fi
        ARIA+=("--continue=true")
        ;;

      --limit-rate)
        need_arg $# "$arg"; shift; ARIA+=("--max-download-limit=$1") ;;
      --limit-rate=*) ARIA+=("--max-download-limit=''${arg#--limit-rate=}") ;;

      --connect-timeout)
        need_arg $# "$arg"; shift; ARIA+=("--connect-timeout=''${1%%.*}") ;;
      --connect-timeout=*) ARIA+=("--connect-timeout=''${arg#--connect-timeout=}") ;;

      --retry)
        need_arg $# "$arg"; shift; ARIA+=("--max-tries=$1") ;;
      --retry=*) ARIA+=("--max-tries=''${arg#--retry=}") ;;

      -x | --proxy)
        need_arg $# "$arg"; shift; ARIA+=("--all-proxy=$1") ;;

      # Everything below is curl doing something aria2c simply cannot.
      -X | --request)
        bail "curl $arg sends a non-GET method, which aria2c cannot do" ;;
      -d | --data | --data-* | -F | --form | --form-*)
        bail "curl $arg sends a request body, which aria2c cannot do" ;;
      -T | --upload-file)
        bail "curl $arg uploads, which aria2c cannot do" ;;
      -I | --head)
        bail "curl $arg makes a HEAD request, which aria2c cannot do" ;;
      -m | --max-time | --max-time=*)
        bail "curl $arg caps total transfer time, which aria2c has no equivalent for" ;;
      -w | --write-out | --write-out=*)
        bail "curl $arg formats a report from response metadata, which aria2c does not expose" ;;
      -K | --config)
        bail "curl $arg reads options from a file, which fct will not second-guess" ;;
      --unix-socket | --unix-socket=* | --abstract-unix-socket)
        bail "curl $arg talks over a unix socket, which aria2c cannot" ;;
      --resolve | --resolve=* | --interface | --dns-servers)
        bail "curl $arg overrides name resolution, which aria2c cannot" ;;
      -r | --range | --range=*)
        bail "curl $arg requests a byte range, which conflicts with how aria2c splits a file" ;;
      -N | --no-buffer | -z | --time-cond)
        bail "curl $arg has no aria2c equivalent" ;;
      --help | --version | -V)
        bail "curl $arg should come from the real curl" ;;

      -*) bail "curl $arg is not in fct's translation table" ;;
      *) URLS+=("$arg") ;;
    esac
    shift
  done

  if [ "''${#URLS[@]}" -eq 0 ]; then
    bail "no URL was given"
  fi

  if [ "''${#URLS[@]}" -gt 1 ]; then
    bail "several URLs were given, and aria2c would treat them as mirrors of one file rather than as separate downloads"
  fi

  URL="''${URLS[0]}"

  # --- torrents --------------------------------------------------------------

  if fct_is_torrent "$URL"; then
    declare -a BT=()
    while IFS= read -r line; do BT+=("$line"); done < <(fct_aria_common)
    BT+=("''${ARIA[@]}" "--seed-time=0" "--bt-save-metadata=true")
    if [ -n "$OUTPUT_DIR" ]; then BT+=("--dir=$OUTPUT_DIR"); fi

    if fct_is_dry_run; then
      fct_dry_translated aria2c "''${BT[@]}" "$URL"
    fi

    fct_begin curl "$URL" "''${OUTPUT_DIR:-$PWD}"
    set +e
    fct_run_aria2 "''${BT[@]}" "$URL"
    RC=$?
    set -e
    if [ "$RC" -eq 0 ]; then fct_finish_ok; else
      fct_finish_fail "Downloading the torrent at $URL failed; aria2c exited $RC."
    fi
    exit "$RC"
  fi

  # --- the gate --------------------------------------------------------------

  if [ -z "$OUTFILE" ] && [ "$REMOTE_NAME" = 0 ]; then
    bail "no output file was named, so curl would be writing to standard output and aria2c cannot"
  fi

  if [ "$OUTFILE" = "-" ]; then
    bail "the output is standard output, which aria2c cannot write to"
  fi

  # --- assemble --------------------------------------------------------------
  #
  # fct's defaults go first and the flags derived from what the user typed go
  # after them, because aria2c takes the last occurrence of an option. Appending
  # the other way round is how --no-clobber ends up silently overridden by the
  # default --allow-overwrite=true.

  declare -a FINAL=()
  while IFS= read -r line; do FINAL+=("$line"); done < <(fct_aria_common)
  FINAL+=("''${ARIA[@]}")

  if [ "$QUIET" = 1 ]; then FINAL+=("--quiet=true"); fi

  DEST=""
  if [ -n "$OUTFILE" ]; then
    case "$OUTFILE" in
      /*) DEST="$OUTFILE" ;;
      *) DEST="''${OUTPUT_DIR:-$PWD}/$OUTFILE" ;;
    esac
    FINAL+=("--dir=$(dirname -- "$DEST")" "--out=$(basename -- "$DEST")")
  else
    # -O: aria2c already names the file after the URL.
    DEST="''${OUTPUT_DIR:-$PWD}"
    FINAL+=("--dir=$DEST")
  fi

  if fct_is_dry_run; then
    fct_dry_translated aria2c "''${FINAL[@]}" "$URL"
  fi

  fct_begin curl "$URL" "$DEST"

  set +e
  fct_run_aria2 "''${FINAL[@]}" "$URL"
  RC=$?
  set -e

  if [ "$RC" -eq 0 ]; then
    BYTES=null
    if [ -f "$DEST" ]; then
      BYTES="$(stat -c %s -- "$DEST" 2>/dev/null || echo null)"
    fi
    fct_finish_ok 1 "$BYTES"
  else
    fct_finish_fail "Downloading $URL to $DEST failed; aria2c exited $RC."
  fi
  exit "$RC"
''
