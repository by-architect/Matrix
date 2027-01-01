# fct-rsync — the real rsync, with fct's live progress and one log record.
# Returns the script text; transfer.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-rsync — the real rsync, with fct's logging and live progress around it.
  #
  # Nothing is translated; rsync is where the other file wrappers are trying to
  # get to. This exists so an rsync you ran by hand is as visible in
  # `matrix log file` and `matrix status` as one that arrived via cp.
  #
  # The only change made to the command is adding --info=progress2 when no
  # progress reporting was requested. If you asked for -P, --progress, --info=
  # or -q yourself, that choice is left exactly as you made it and fct reads
  # whatever comes out without insisting on its own format.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="rsync"

  declare -a FLAGS=("$@")
  declare -a PATHS=()
  WANTS_OWN_PROGRESS=1
  END_OF_OPTS=0
  SKIP_VALUE=0

  # Option values such as the shell in -e "ssh -p 2222" are not sources.
  # Split short flags only for tracking. rsync receives the original argv.
  fct_expand_shorts "efBM@T" "" "$@"
  for arg in "''${FCT_ARGV[@]}"; do
    if [ "$SKIP_VALUE" = 1 ]; then
      SKIP_VALUE=0
      continue
    fi
    if [ "$END_OF_OPTS" = 1 ]; then
      PATHS+=("$arg")
      continue
    fi
    case "$arg" in
      --) END_OF_OPTS=1 ;;
      -e | -f | -B | -M | -@ | -T | --rsh | --rsync-path | --remote-option | --port | --address | \
      --filter | --exclude | --include | --exclude-from | --include-from | --files-from | --password-file | \
      --bwlimit | --timeout | --contimeout | --max-size | --min-size | --partial-dir | --temp-dir | \
      --backup-dir | --link-dest | --copy-dest | --compare-dest | --chmod | --chown | --out-format)
        SKIP_VALUE=1 ;;
      --info=* | --progress | --no-progress | -q | --quiet | --stats)
        WANTS_OWN_PROGRESS=0 ;;
      -*P*) WANTS_OWN_PROGRESS=0 ;;
      -*) ;;
      *) PATHS+=("$arg") ;;
    esac
  done

  if [ "$WANTS_OWN_PROGRESS" = 1 ]; then
    FLAGS=("--info=progress2" "--outbuf=L" "--out-format=FCTFILE %f" "--stats" "$@")
  fi

  SOURCE=""
  TARGET=""
  if [ "''${#PATHS[@]}" -ge 2 ]; then
    SOURCE="''${PATHS[0]}"
    TARGET="''${PATHS[-1]}"
  fi

  if fct_is_dry_run; then
    fct_dry_translated rsync "''${FLAGS[@]}"
  fi

  fct_begin rsync "$SOURCE" "$TARGET"

  set +e
  rsync "''${FLAGS[@]}" 2>&1 | fct_cr_to_nl | fct_progress_rsync
  RC="''${PIPESTATUS[0]}"
  set -e

  read -r STAT_FILES STAT_BYTES < "$FCT_STATS_FILE" || true

  if [ "$RC" -eq 0 ]; then
    fct_finish_ok "''${STAT_FILES:-0}" "''${STAT_BYTES:-0}"
  else
    fct_finish_fail "Syncing ''${SOURCE:-the given paths} to ''${TARGET:-the destination} failed; rsync exited $RC."
  fi
  exit "$RC"
''
