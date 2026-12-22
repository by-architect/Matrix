# fct-cp — cp done by rsync, with live progress and one log record.
# A flag it cannot translate makes it run the real cp instead.
# Returns the script text; file-ops.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-cp — GNU cp, executed by rsync, with an aggregate progress percentage
  # and a logged history entry.
  #
  # Anything the translation table below does not know about forces a fallback
  # to the real cp. That is the safe default and it is deliberate: silently
  # passing an unrecognised flag through to rsync would be how you lose data,
  # because several single letters mean completely different things to the two
  # tools (cp -l is "hardlink", rsync -l is "copy symlinks as symlinks"; cp -H
  # and rsync -H are equally unrelated).
  #
  # Known fidelity difference: cp -a implies --preserve=all, which includes
  # xattrs and ACLs. This maps -a to `rsync -aH` and leaves -A/-X off, because
  # rsync exits 23 when it cannot set an xattr — copying to a FAT-formatted USB
  # stick with `cp -a` would start reporting failures it never used to. Spelling
  # out --preserve=xattr/context/all explicitly does add -X/-A, on the grounds
  # that asking for it by name means you meant it.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="cp"

  declare -a SOURCES=()
  declare -a FLAGS=()
  DEST=""
  HAVE_DEST=0
  TARGET_DIR=""
  NO_TARGET_DIR=0
  RECURSIVE=0
  DEREF_SET=0
  PARENTS=0
  FCT_VERBOSE=0

  # --preserve tracking. cp's default is --preserve=mode (plus timestamps only
  # under -p/-a), so start from mode only.
  P_MODE=1
  P_TIME=0
  P_OWN=0
  P_LINKS=0
  P_XATTR=0
  P_ACL=0

  # Collected verbatim so a fallback re-runs exactly what the user typed.
  declare -a ORIGINAL=("$@")

  bail() {
    fct_fallback "$1" cp "''${ORIGINAL[@]}"
  }

  preserve_set() {
    local list="$1" value="$2" item
    local -a items=()
    IFS=',' read -r -a items <<< "$list"
    for item in "''${items[@]}"; do
      case "$item" in
        mode) P_MODE="$value" ;;
        timestamps) P_TIME="$value" ;;
        ownership) P_OWN="$value" ;;
        links) P_LINKS="$value" ;;
        xattr) P_XATTR="$value" ;;
        context) P_XATTR="$value" ;;
        all)
          P_MODE="$value"; P_TIME="$value"; P_OWN="$value"
          P_LINKS="$value"; P_XATTR="$value"; P_ACL="$value"
          ;;
        *) bail "cp --preserve=$item has no rsync equivalent" ;;
      esac
    done
  }

  # --- argument parsing ------------------------------------------------------

  END_OF_OPTS=0
  declare -a OPERANDS=()

  while [ $# -gt 0 ]; do
    arg="$1"

    if [ "$END_OF_OPTS" = 1 ]; then
      OPERANDS+=("$arg"); shift; continue
    fi

    case "$arg" in
      --)
        END_OF_OPTS=1; shift; continue
        ;;

      --recursive) RECURSIVE=1 ;;
      --archive)
        RECURSIVE=1; P_MODE=1; P_TIME=1; P_OWN=1; P_LINKS=1
        DEREF_SET=1; FLAGS+=("--links")
        ;;
      --preserve) preserve_set "mode,ownership,timestamps" 1 ;;
      --preserve=*) preserve_set "''${arg#--preserve=}" 1 ;;
      --no-preserve=*) preserve_set "''${arg#--no-preserve=}" 0 ;;
      --no-dereference) DEREF_SET=1; FLAGS+=("--links") ;;
      --dereference) DEREF_SET=1; FLAGS+=("--copy-links") ;;
      --update) FLAGS+=("--update") ;;
      --verbose) FCT_VERBOSE=1 ;;
      --no-clobber) FLAGS+=("--ignore-existing") ;;
      --force) : ;;  # rsync writes to a temp file and renames, which covers it
      --one-file-system) FLAGS+=("--one-file-system") ;;
      --sparse=always) FLAGS+=("--sparse") ;;
      --sparse=never | --sparse=auto) : ;;
      --parents) PARENTS=1 ;;
      --strip-trailing-slashes) : ;;  # sources are always stripped, see below
      --target-directory=*) TARGET_DIR="''${arg#--target-directory=}" ;;
      --target-directory)
        shift; [ $# -gt 0 ] || bail "cp --target-directory needs an argument"
        TARGET_DIR="$1"
        ;;
      --no-target-directory) NO_TARGET_DIR=1 ;;

      # Everything below is expressible in cp but not in rsync.
      --interactive) bail "cp --interactive prompts per file, which rsync cannot do" ;;
      --link) bail "cp --link creates hard links, which rsync cannot do" ;;
      --symbolic-link) bail "cp --symbolic-link creates symlinks, which rsync cannot do" ;;
      --reflink | --reflink=*) bail "cp --reflink uses filesystem copy-on-write, which rsync has no access to" ;;
      --backup | --backup=* | --suffix=*) bail "cp --backup has no rsync equivalent" ;;
      --context | --context=*) bail "cp --context sets SELinux labels, which rsync cannot do" ;;
      --attributes-only) bail "cp --attributes-only has no rsync equivalent" ;;
      --copy-contents) bail "cp --copy-contents has no rsync equivalent" ;;
      --help | --version) bail "cp $arg should come from the real cp" ;;
      --*) bail "cp $arg is not in fct's translation table" ;;

      -)
        OPERANDS+=("$arg")
        ;;
      -*)
        # Short flags, possibly bundled (-rf, -av, -rt DIR).
        i=1
        while [ "$i" -lt "''${#arg}" ]; do
          c="''${arg:$i:1}"
          case "$c" in
            r | R) RECURSIVE=1 ;;
            a)
              RECURSIVE=1; P_MODE=1; P_TIME=1; P_OWN=1; P_LINKS=1
              DEREF_SET=1; FLAGS+=("--links")
              ;;
            p) P_MODE=1; P_TIME=1; P_OWN=1 ;;
            d) DEREF_SET=1; FLAGS+=("--links"); P_LINKS=1 ;;
            P) DEREF_SET=1; FLAGS+=("--links") ;;
            L) DEREF_SET=1; FLAGS+=("--copy-links") ;;
            u) FLAGS+=("--update") ;;
            v) FCT_VERBOSE=1 ;;
            n) FLAGS+=("--ignore-existing") ;;
            f) : ;;
            x) FLAGS+=("--one-file-system") ;;
            T) NO_TARGET_DIR=1 ;;
            t)
              # -t takes the rest of this word as its value, or the next word.
              if [ "$((i + 1))" -lt "''${#arg}" ]; then
                TARGET_DIR="''${arg:$((i + 1))}"
                i="''${#arg}"
              else
                shift
                [ $# -gt 0 ] || bail "cp -t needs an argument"
                TARGET_DIR="$1"
              fi
              ;;
            i) bail "cp -i prompts per file, which rsync cannot do" ;;
            l) bail "cp -l creates hard links, which rsync cannot do" ;;
            s) bail "cp -s creates symlinks, which rsync cannot do" ;;
            b) bail "cp -b has no rsync equivalent" ;;
            S) bail "cp -S has no rsync equivalent" ;;
            Z) bail "cp -Z sets SELinux labels, which rsync cannot do" ;;
            H) bail "cp -H follows only command-line symlinks, which rsync cannot express" ;;
            *) bail "cp -$c is not in fct's translation table" ;;
          esac
          i=$((i + 1))
        done
        ;;

      *) OPERANDS+=("$arg") ;;
    esac
    shift
  done

  # --- operands --------------------------------------------------------------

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
    bail "cp needs a source and a destination"
  fi

  # Without -r, cp refuses directories with a specific error and a non-zero
  # exit; rsync merely skips them and succeeds. Hand those cases back so the
  # behaviour and the message stay exactly cp's.
  if [ "$RECURSIVE" = 0 ]; then
    for s in "''${SOURCES[@]}"; do
      if [ -d "$s" ]; then
        bail "cp without -r reports an error for directory '$s'"
      fi
    done
  fi

  # --- assemble rsync flags --------------------------------------------------

  if [ "$RECURSIVE" = 1 ]; then FLAGS+=("--recursive"); fi
  if [ "$DEREF_SET" = 0 ]; then FLAGS+=("--copy-links"); fi
  if [ "$P_MODE" = 1 ]; then FLAGS+=("--perms"); fi
  if [ "$P_TIME" = 1 ]; then FLAGS+=("--times"); fi
  if [ "$P_LINKS" = 1 ]; then FLAGS+=("--hard-links"); fi
  if [ "$P_XATTR" = 1 ]; then FLAGS+=("--xattrs"); fi
  if [ "$P_ACL" = 1 ]; then FLAGS+=("--acls"); fi
  if [ "$PARENTS" = 1 ]; then FLAGS+=("--relative"); fi
  # rsync -o/-g only work as root; asking for them as an ordinary user makes
  # rsync warn and exit 23, whereas cp -p quietly keeps whatever ownership it
  # can. Only request them when they can actually be honoured.
  if [ "$P_OWN" = 1 ] && [ "$(id -u)" -eq 0 ]; then
    FLAGS+=("--owner" "--group")
  fi
  # rsync -a implies -D (devices and specials); cp -a copies them too.
  if [ "$RECURSIVE" = 1 ]; then FLAGS+=("--devices" "--specials"); fi

  FLAGS+=("--info=progress2" "--outbuf=L" "--out-format=FCTFILE %f" "--stats")

  # --- source/destination shapes ---------------------------------------------
  # Shared with fct-mv; see fct_shape in lib.sh for why this is subtle.

  SHAPE_SOURCES=("''${SOURCES[@]}")
  SHAPE_DEST="$DEST"
  SHAPE_TARGET_DIR="$TARGET_DIR"
  SHAPE_NO_TARGET_DIR="$NO_TARGET_DIR"
  SHAPE_PARENTS="$PARENTS"
  fct_shape

  # --- run -------------------------------------------------------------------

  if fct_is_dry_run; then
    fct_dry_translated rsync "''${FLAGS[@]}" "''${SHAPE_SRC_ARGS[@]}" "$SHAPE_DST_ARG"
  fi

  fct_begin cp "$(fct_abspath "''${SOURCES[0]}")" "$(fct_abspath "$DEST")"

  set +e
  rsync "''${FLAGS[@]}" "''${SHAPE_SRC_ARGS[@]}" "$SHAPE_DST_ARG" 2>&1 | fct_cr_to_nl | fct_progress_rsync
  RC="''${PIPESTATUS[0]}"
  set -e

  read -r STAT_FILES STAT_BYTES < "$FCT_STATS_FILE" || true

  if [ "$RC" -eq 0 ]; then
    fct_finish_ok "''${STAT_FILES:-0}" "''${STAT_BYTES:-0}"
  else
    fct_finish_fail "Copying ''${SOURCES[0]} to $DEST failed; rsync exited $RC (see the messages above for the failing path)."
  fi
  exit "$RC"
''
