# fct-wget — wget downloads go through aria2c (several connections);
# the few uses it cannot translate run the real wget.
# Returns the script text; download.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-wget — wget, executed by aria2c across several connections at once.
  #
  # wget is a much better fit for this than curl is: it exists to save files, so
  # most invocations convert cleanly and the gate below only has to catch the
  # handful that do not.
  #
  # Falls back to the real wget for:
  #   * -O -            output to standard output, which aria2c cannot write to
  #   * -r -m -p ...    recursive mirroring, which aria2c does not implement at
  #                     all — there is no partial version of this to attempt
  #   * --post-data     request bodies, same limit as curl
  #   * -o FILE         wget's log-file redirect (note: lowercase -o is the log,
  #                     uppercase -O is the output document — getting these two
  #                     the wrong way round would write the download into what
  #                     the user expected to be a log)
  #   * -N              timestamping, which needs a conditional request
  #
  # Exit codes on failure are aria2c's, not wget's.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="wget"

  declare -a ORIGINAL=("$@")
  declare -a URLS=()
  declare -a ARIA=()
  OUTFILE=""
  OUTPUT_DIR=""
  INPUT_FILE=""
  QUIET=0
  END_OF_OPTS=0

  bail() {
    fct_fallback "$1" wget "''${ORIGINAL[@]}"
  }

  need_arg() {
    if [ "$1" -lt 2 ]; then
      bail "wget $2 needs an argument"
    fi
  }

  # -nc/-nv/-nd/-np/-nH and -4/-6 are single options, not bundles, so they are
  # passed through the expander untouched.
  fct_expand_shorts "OPtTUioleARDIXBwQ" "-nc -nv -nd -np -nH -4 -6" "$@"
  set -- "''${FCT_ARGV[@]}"

  while [ $# -gt 0 ]; do
    arg="$1"

    if [ "$END_OF_OPTS" = 1 ]; then
      URLS+=("$arg"); shift; continue
    fi

    case "$arg" in
      --) END_OF_OPTS=1; shift; continue ;;

      -O | --output-document)
        need_arg $# "$arg"; shift; OUTFILE="$1" ;;
      --output-document=*) OUTFILE="''${arg#--output-document=}" ;;

      -P | --directory-prefix)
        need_arg $# "$arg"; shift; OUTPUT_DIR="$1" ;;
      --directory-prefix=*) OUTPUT_DIR="''${arg#--directory-prefix=}" ;;

      -i | --input-file)
        need_arg $# "$arg"; shift; INPUT_FILE="$1" ;;
      --input-file=*) INPUT_FILE="''${arg#--input-file=}" ;;

      -c | --continue) ARIA+=("--continue=true") ;;
      -q | --quiet) QUIET=1 ;;
      -v | --verbose | -nv | --no-verbose | --show-progress | --progress=*) : ;;
      -d | --debug | -S | --server-response) : ;;
      -nd | -nH | -x | --force-directories) : ;;
      -4 | --inet4-only) ARIA+=("--disable-ipv6=true") ;;
      -6 | --inet6-only) : ;;

      -nc | --no-clobber)
        ARIA+=("--auto-file-renaming=false" "--allow-overwrite=false") ;;

      --limit-rate=*) ARIA+=("--max-download-limit=''${arg#--limit-rate=}") ;;
      --limit-rate)
        need_arg $# "$arg"; shift; ARIA+=("--max-download-limit=$1") ;;

      -t | --tries)
        need_arg $# "$arg"; shift; ARIA+=("--max-tries=$1") ;;
      --tries=*) ARIA+=("--max-tries=''${arg#--tries=}") ;;

      -T | --timeout)
        need_arg $# "$arg"; shift; ARIA+=("--timeout=$1") ;;
      --timeout=*) ARIA+=("--timeout=''${arg#--timeout=}") ;;
      --connect-timeout=*) ARIA+=("--connect-timeout=''${arg#--connect-timeout=}") ;;
      --read-timeout=*) ARIA+=("--timeout=''${arg#--read-timeout=}") ;;

      -w | --wait)
        need_arg $# "$arg"; shift; ARIA+=("--interval=$1") ;;

      --user=*) ARIA+=("--http-user=''${arg#--user=}") ;;
      --password=*) ARIA+=("--http-passwd=''${arg#--password=}") ;;
      --http-user=*) ARIA+=("--http-user=''${arg#--http-user=}") ;;
      --http-password=*) ARIA+=("--http-passwd=''${arg#--http-password=}") ;;

      --header=*) ARIA+=("--header=''${arg#--header=}") ;;
      --header)
        need_arg $# "$arg"; shift; ARIA+=("--header=$1") ;;

      -U | --user-agent)
        need_arg $# "$arg"; shift; ARIA+=("--user-agent=$1") ;;
      --user-agent=*) ARIA+=("--user-agent=''${arg#--user-agent=}") ;;

      --referer=*) ARIA+=("--referer=''${arg#--referer=}") ;;
      --no-check-certificate) ARIA+=("--check-certificate=false") ;;
      --load-cookies=*) ARIA+=("--load-cookies=''${arg#--load-cookies=}") ;;
      --content-disposition) ARIA+=("--content-disposition=true") ;;
      --trust-server-names) ARIA+=("--content-disposition=true") ;;

      -e | --execute)
        bail "wget $arg injects wgetrc settings, which fct will not second-guess" ;;
      -o | --output-file | --output-file=*)
        bail "wget $arg redirects wget's own log to a file, which aria2c has no equivalent for" ;;
      -r | --recursive | -m | --mirror | -p | --page-requisites | -np | \
      --no-parent | -l | --level | -k | --convert-links | -K | -A | -R | \
      --accept=* | --reject=* | -D | -I | -X | --spider)
        bail "wget $arg mirrors recursively, which aria2c cannot do at all" ;;
      --post-data | --post-data=* | --post-file | --post-file=* | --method | --method=* | --body-data=*)
        bail "wget $arg sends a request body, which aria2c cannot do" ;;
      -N | --timestamping)
        bail "wget $arg makes a conditional request, which aria2c cannot do" ;;
      -b | --background)
        bail "wget $arg detaches into the background, which would leave fct with nothing to track" ;;
      -Q | --quota | -B | --base)
        bail "wget $arg has no aria2c equivalent" ;;
      --help | --version | -V | -h)
        bail "wget $arg should come from the real wget" ;;

      -*) bail "wget $arg is not in fct's translation table" ;;
      *) URLS+=("$arg") ;;
    esac
    shift
  done

  if [ -n "$INPUT_FILE" ]; then
    # aria2c reads a URI list with the same flag, and downloads them for real
    # rather than treating them as mirrors, so this one converts directly.
    ARIA+=("--input-file=$INPUT_FILE")
  elif [ "''${#URLS[@]}" -eq 0 ]; then
    bail "no URL was given"
  elif [ "''${#URLS[@]}" -gt 1 ]; then
    bail "several URLs were given, and aria2c would treat them as mirrors of one file rather than as separate downloads"
  fi

  URL=""
  if [ "''${#URLS[@]}" -gt 0 ]; then URL="''${URLS[0]}"; fi

  if [ "$OUTFILE" = "-" ]; then
    bail "the output is standard output, which aria2c cannot write to"
  fi

  # --- torrents --------------------------------------------------------------

  if [ -n "$URL" ] && fct_is_torrent "$URL"; then
    declare -a BT=()
    while IFS= read -r line; do BT+=("$line"); done < <(fct_aria_common)
    BT+=("''${ARIA[@]}" "--seed-time=0" "--bt-save-metadata=true")
    if [ -n "$OUTPUT_DIR" ]; then BT+=("--dir=$OUTPUT_DIR"); fi

    if fct_is_dry_run; then
      fct_dry_translated aria2c "''${BT[@]}" "$URL"
    fi

    fct_begin wget "$URL" "''${OUTPUT_DIR:-$PWD}"
    set +e
    fct_run_aria2 "''${BT[@]}" "$URL"
    RC=$?
    set -e
    if [ "$RC" -eq 0 ]; then fct_finish_ok; else
      fct_finish_fail "Downloading the torrent at $URL failed; aria2c exited $RC."
    fi
    exit "$RC"
  fi

  # --- assemble --------------------------------------------------------------
  #
  # fct's defaults go first and the flags derived from what the user typed go
  # after them, because aria2c takes the last occurrence of an option. Appending
  # the other way round is how -nc ends up silently overridden by the default
  # --allow-overwrite=true.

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
    DEST="''${OUTPUT_DIR:-$PWD}"
    FINAL+=("--dir=$DEST")
  fi

  declare -a TAIL=()
  if [ -n "$URL" ]; then TAIL=("$URL"); fi

  if fct_is_dry_run; then
    fct_dry_translated aria2c "''${FINAL[@]}" "''${TAIL[@]}"
  fi

  fct_begin wget "''${URL:-$INPUT_FILE}" "$DEST"

  set +e
  fct_run_aria2 "''${FINAL[@]}" "''${TAIL[@]}"
  RC=$?
  set -e

  if [ "$RC" -eq 0 ]; then
    BYTES=null
    if [ -f "$DEST" ]; then
      BYTES="$(stat -c %s -- "$DEST" 2>/dev/null || echo null)"
    fi
    fct_finish_ok 1 "$BYTES"
  else
    fct_finish_fail "Downloading ''${URL:-the list in $INPUT_FILE} to $DEST failed; aria2c exited $RC."
  fi
  exit "$RC"
''
