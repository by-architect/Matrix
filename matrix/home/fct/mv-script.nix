# fct-mv — mv with one log record; uses rsync (with progress) only when
# moving between disks, a plain rename otherwise.
# Returns the script text; file-ops.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-mv — GNU mv, logged, and executed by rsync only when that is actually
  # the right tool.
  #
  # A move within one filesystem is a rename(2): the kernel rewrites one
  # directory entry and the data never moves. Routing that through rsync would
  # turn an instant, atomic operation into a full read-write of every byte, and
  # would open a window in which the data exists in two places and neither is
  # authoritative. So same-device moves run the real mv and are simply logged;
  # only a genuine cross-filesystem move — where mv itself would fall back to
  # copy-then-delete anyway — goes through rsync, which at least buys a progress
  # percentage for the wait.
  #
  # --remove-source-files is applied by rsync only to files it has confirmed as
  # transferred, and the empty-directory prune afterwards runs only on exit 0.
  # A failed move therefore leaves the source completely intact.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="mv"

  declare -a ORIGINAL=("$@")
  declare -a SOURCES=()
  declare -a FLAGS=()
  declare -a OPERANDS=()
  DEST=""
  HAVE_DEST=0
  TARGET_DIR=""
  NO_TARGET_DIR=0
  FCT_VERBOSE=0
  END_OF_OPTS=0

  bail() {
    fct_fallback "$1" mv "''${ORIGINAL[@]}"
  }

  # --- argument parsing ------------------------------------------------------

  while [ $# -gt 0 ]; do
    arg="$1"

    if [ "$END_OF_OPTS" = 1 ]; then
      OPERANDS+=("$arg"); shift; continue
    fi

    case "$arg" in
      --) END_OF_OPTS=1; shift; continue ;;

      --force) : ;;  # rsync overwrites by default
      --update) FLAGS+=("--update") ;;
      --verbose) FCT_VERBOSE=1 ;;
      --no-clobber) FLAGS+=("--ignore-existing") ;;
      --strip-trailing-slashes) : ;;  # sources are always stripped, see fct_shape
      --target-directory=*) TARGET_DIR="''${arg#--target-directory=}" ;;
      --target-directory)
        shift; [ $# -gt 0 ] || bail "mv --target-directory needs an argument"
        TARGET_DIR="$1"
        ;;
      --no-target-directory) NO_TARGET_DIR=1 ;;

      --interactive) bail "mv --interactive prompts per file, which rsync cannot do" ;;
      --backup | --backup=* | --suffix=*) bail "mv --backup has no rsync equivalent" ;;
      --context | --context=*) bail "mv --context sets SELinux labels, which rsync cannot do" ;;
      --help | --version) bail "mv $arg should come from the real mv" ;;
      --*) bail "mv $arg is not in fct's translation table" ;;

      -) OPERANDS+=("$arg") ;;
      -*)
        i=1
        while [ "$i" -lt "''${#arg}" ]; do
          c="''${arg:$i:1}"
          case "$c" in
            f) : ;;
            u) FLAGS+=("--update") ;;
            v) FCT_VERBOSE=1 ;;
            n) FLAGS+=("--ignore-existing") ;;
            T) NO_TARGET_DIR=1 ;;
            t)
              if [ "$((i + 1))" -lt "''${#arg}" ]; then
                TARGET_DIR="''${arg:$((i + 1))}"
                i="''${#arg}"
              else
                shift
                [ $# -gt 0 ] || bail "mv -t needs an argument"
                TARGET_DIR="$1"
              fi
              ;;
            i) bail "mv -i prompts per file, which rsync cannot do" ;;
            b) bail "mv -b has no rsync equivalent" ;;
            S) bail "mv -S has no rsync equivalent" ;;
            Z) bail "mv -Z sets SELinux labels, which rsync cannot do" ;;
            *) bail "mv -$c is not in fct's translation table" ;;
          esac
          i=$((i + 1))
        done
        ;;

      *) OPERANDS+=("$arg") ;;
    esac
    shift
  done

  if [ -n "$TARGET_DIR" ]; then
    SOURCES=("''${OPERANDS[@]}")
    DEST="$TARGET_DIR"
    HAVE_DEST=1
  elif [ "''${#OPERANDS[@]}" -ge 2 ]; then
    DEST="''${OPERANDS[-1]}"
    HAVE_DEST=1
    SOURCES=("''${OPERANDS[@]:0:''${#OPERANDS[@]}-1}")
  fi

  if [ "$HAVE_DEST" = 0 ] || [ "''${#SOURCES[@]}" -eq 0 ]; then
    bail "mv needs a source and a destination"
  fi

  # --- rename or transfer? ---------------------------------------------------

  DEST_DEV="$(fct_device_of "$DEST")"
  SAME_DEVICE=1
  for s in "''${SOURCES[@]}"; do
    if [ "$(fct_device_of "$s")" != "$DEST_DEV" ]; then
      SAME_DEVICE=0
      break
    fi
  done

  if [ "$SAME_DEVICE" = 1 ]; then
    if fct_is_dry_run; then
      printf 'RENAME: mv %s\n' "''${ORIGINAL[*]}"
      exit 0
    fi

    fct_begin mv "$(fct_abspath "''${SOURCES[0]}")" "$(fct_abspath "$DEST")"
    set +e
    command mv "''${ORIGINAL[@]}"
    RC=$?
    set -e
    if [ "$RC" -eq 0 ]; then
      fct_finish_ok
    else
      fct_finish_fail "Renaming ''${SOURCES[0]} to $DEST failed; mv exited $RC (see the message above)."
    fi
    exit "$RC"
  fi

  # --- cross-filesystem move via rsync ---------------------------------------

  FLAGS+=(
    "--archive" "--hard-links" "--remove-source-files"
    "--info=progress2" "--outbuf=L" "--out-format=FCTFILE %f" "--stats"
  )

  SHAPE_SOURCES=("''${SOURCES[@]}")
  SHAPE_DEST="$DEST"
  SHAPE_TARGET_DIR="$TARGET_DIR"
  SHAPE_NO_TARGET_DIR="$NO_TARGET_DIR"
  SHAPE_PARENTS=0
  fct_shape

  if fct_is_dry_run; then
    fct_dry_translated rsync "''${FLAGS[@]}" "''${SHAPE_SRC_ARGS[@]}" "$SHAPE_DST_ARG"
  fi

  fct_begin mv "$(fct_abspath "''${SOURCES[0]}")" "$(fct_abspath "$DEST")"

  set +e
  rsync "''${FLAGS[@]}" "''${SHAPE_SRC_ARGS[@]}" "$SHAPE_DST_ARG" 2>&1 | fct_cr_to_nl | fct_progress_rsync
  RC="''${PIPESTATUS[0]}"
  set -e

  read -r STAT_FILES STAT_BYTES < "$FCT_STATS_FILE" || true

  if [ "$RC" -eq 0 ]; then
    # rsync removed the transferred files but leaves the directory skeleton
    # behind; a move has to take that with it. Only reached on exit 0, so a
    # partial transfer never deletes anything.
    for s in "''${SOURCES[@]}"; do
      if [ -d "$s" ]; then
        find "$s" -depth -type d -empty -delete 2>/dev/null || true
      fi
    done
    fct_finish_ok "''${STAT_FILES:-0}" "''${STAT_BYTES:-0}"
  else
    fct_finish_fail "Moving ''${SOURCES[0]} to $DEST across filesystems failed; rsync exited $RC and the source was left untouched."
  fi
  exit "$RC"
''
