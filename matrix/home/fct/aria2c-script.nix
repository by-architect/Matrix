# fct-aria2c — the real aria2c, with fct's live progress and one log record.
# Returns the script text; download.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-aria2c — the real aria2c, with fct's logging and live progress wrapped
  # around it.
  #
  # Nothing is translated here; aria2c is already the destination every other
  # download wrapper is aiming for. This exists so a download you started by
  # typing aria2c yourself shows up in `matrix log file` and `matrix status`
  # alongside the ones that arrived via curl or wget, instead of being the one
  # transfer on the machine that is invisible.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="aria2c"

  declare -a ORIGINAL=("$@")
  URL=""
  DEST="$PWD"

  # Read-only scan for the first URL and the destination directory, purely so
  # the log entry has a meaningful source and target. Option parsing is left
  # entirely to aria2c.
  want_dir=0
  for arg in "$@"; do
    if [ "$want_dir" = 1 ]; then
      DEST="$arg"
      want_dir=0
      continue
    fi
    case "$arg" in
      --dir=*) DEST="''${arg#--dir=}" ;;
      -d) want_dir=1 ;;
      -*) ;;
      *) if [ -z "$URL" ]; then URL="$arg"; fi ;;
    esac
  done

  if fct_is_dry_run; then
    fct_dry_translated aria2c "''${ORIGINAL[@]}"
  fi

  fct_begin aria2c "$URL" "$DEST"

  set +e
  fct_run_aria2 "''${ORIGINAL[@]}"
  RC=$?
  set -e

  if [ "$RC" -eq 0 ]; then
    fct_finish_ok
  else
    fct_finish_fail "Downloading ''${URL:-the requested files} to $DEST failed; aria2c exited $RC."
  fi
  exit "$RC"
''
