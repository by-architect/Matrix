# fct-rm — rm that moves things to the trash (the one Nautilus uses)
# instead of deleting them, with one log record.
# Returns the script text; file-ops.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-rm — GNU rm that moves to the trash instead of unlinking.
  #
  # The trash is the FreeDesktop one (~/.local/share/Trash/{files,info}), not a
  # private directory, so Nautilus lists what you deleted and its Restore button
  # works. `fct-trash` does the same from the terminal.
  #
  # Within one filesystem this is a rename, so `rm -rf` stays as fast as it ever
  # was; only a file living on another filesystem than the trash gets a real
  # transfer, and even then it prefers that filesystem's own .Trash-$UID over
  # hauling the bytes across.
  #
  # Unlike the other wrappers, an option this does not recognise is a hard error
  # rather than a fallback to the real rm — falling back would permanently
  # delete files on the strength of a flag fct failed to parse. Use `command rm`
  # to bypass fct entirely, or `rm -P` to ask for a permanent delete on purpose.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="rm"

  declare -a ORIGINAL=("$@")
  declare -a OPERANDS=()
  FORCE=0
  RECURSIVE=0
  EMPTY_DIR=0
  PURGE=0
  INTERACTIVE=none
  FCT_VERBOSE=0
  END_OF_OPTS=0
  STATUS=0

  die() {
    printf 'fct-rm: %s\n' "$1" >&2
    printf 'fct-rm: run it as "command rm ..." to bypass fct for this one.\n' >&2
    exit 1
  }

  # --- argument parsing ------------------------------------------------------

  while [ $# -gt 0 ]; do
    arg="$1"

    if [ "$END_OF_OPTS" = 1 ]; then
      OPERANDS+=("$arg"); shift; continue
    fi

    case "$arg" in
      --) END_OF_OPTS=1; shift; continue ;;

      --force) FORCE=1 ;;
      --recursive) RECURSIVE=1 ;;
      --dir) EMPTY_DIR=1 ;;
      --verbose) FCT_VERBOSE=1 ;;
      --interactive) INTERACTIVE=always ;;
      --interactive=*) INTERACTIVE="''${arg#--interactive=}" ;;
      --one-file-system) : ;;  # nothing crosses a mount point here anyway
      --preserve-root | --preserve-root=*) : ;;
      --no-preserve-root) : ;;  # the / guard below is not negotiable
      --purge) PURGE=1 ;;
      --help | --version) fct_fallback "rm $arg should come from the real rm" rm "''${ORIGINAL[@]}" ;;
      --*) die "$arg is not in fct's option table" ;;

      -) OPERANDS+=("$arg") ;;
      -*)
        i=1
        while [ "$i" -lt "''${#arg}" ]; do
          c="''${arg:$i:1}"
          case "$c" in
            f) FORCE=1 ;;
            r | R) RECURSIVE=1 ;;
            d) EMPTY_DIR=1 ;;
            v) FCT_VERBOSE=1 ;;
            i) INTERACTIVE=always ;;
            I) INTERACTIVE=once ;;
            P) PURGE=1 ;;
            *) die "-$c is not in fct's option table" ;;
          esac
          i=$((i + 1))
        done
        ;;

      *) OPERANDS+=("$arg") ;;
    esac
    shift
  done

  if [ "''${#OPERANDS[@]}" -eq 0 ]; then
    if [ "$FORCE" = 1 ]; then exit 0; fi
    printf 'fct-rm: missing operand\n' >&2
    exit 1
  fi

  # --- trash locations -------------------------------------------------------

  TRASH_HOME="''${XDG_DATA_HOME:-$HOME/.local/share}/Trash"
  UID_NUM="$(id -u)"

  ensure_trash() {
    local root="$1"
    mkdir -p "$root/files" "$root/info" 2>/dev/null || return 1
    [ -w "$root/files" ] && [ -w "$root/info" ]
  }

  # The spec says a file should go to a trash directory on its own filesystem
  # when there is one, so deleting a 40GB video off an external drive does not
  # copy 40GB into the home partition. Falls back to the home trash if the other
  # filesystem is read-only or otherwise refuses.
  trash_root_for() {
    local path="$1" topdir candidate
    if [ "$(fct_device_of "$path")" = "$(fct_device_of "$TRASH_HOME")" ]; then
      printf '%s\n' "$TRASH_HOME"
      return 0
    fi
    topdir="$(df --output=target -- "$path" 2>/dev/null | tail -n 1)"
    if [ -n "$topdir" ] && [ -d "$topdir" ]; then
      candidate="$topdir/.Trash-$UID_NUM"
      if ensure_trash "$candidate"; then
        printf '%s\n' "$candidate"
        return 0
      fi
    fi
    printf '%s\n' "$TRASH_HOME"
  }

  # Reserve files/NAME and info/NAME.trashinfo together, appending .2, .3, ...
  # until both are free, the same scheme gvfs uses.
  reserve_name() {
    local root="$1" base="$2" n=2
    local name="$base"
    while [ -e "$root/files/$name" ] || [ -L "$root/files/$name" ] || [ -e "$root/info/$name.trashinfo" ]; do
      name="$base.$n"
      n=$((n + 1))
    done
    printf '%s\n' "$name"
  }

  confirm() {
    local prompt="$1" reply
    printf '%s ' "$prompt" >&2
    read -r reply || return 1
    case "$reply" in
      [yY]*) return 0 ;;
      *) return 1 ;;
    esac
  }

  # --- per-operand work ------------------------------------------------------

  trash_one() {
    local target="$1"
    local abs root name info_path rel base rc

    abs="$(realpath -s -- "$target")"
    base="$(basename -- "$abs")"
    root="$(trash_root_for "$abs")"

    if ! ensure_trash "$root"; then
      printf "fct-rm: cannot write to the trash at %s\n" "$root" >&2
      return 1
    fi

    name="$(reserve_name "$root" "$base")"
    info_path="$root/info/$name.trashinfo"

    # Path is absolute for the home trash, and relative to the mount point for a
    # filesystem's own .Trash-$UID, per the spec.
    if [ "$root" = "$TRASH_HOME" ]; then
      rel="$abs"
    else
      local topdir="''${root%"/.Trash-$UID_NUM"}"
      rel="''${abs#"$topdir"/}"
    fi

    # Info file first: a stray info entry pointing at a file that never moved is
    # recoverable noise, whereas a trashed file with no info entry cannot be
    # restored by anything.
    {
      printf '[Trash Info]\n'
      printf 'Path=%s\n' "$(fct_urlencode "$rel")"
      printf 'DeletionDate=%s\n' "$(date +%Y-%m-%dT%H:%M:%S)"
    } > "$info_path"

    local size=null
    if [ -f "$abs" ] && [ ! -L "$abs" ]; then
      size="$(stat -c %s -- "$abs" 2>/dev/null || echo null)"
    fi

    fct_begin rm "$abs" "$root/files/$name" "$base"

    if [ "$(fct_device_of "$abs")" = "$(fct_device_of "$root/files")" ]; then
      set +e
      command mv -f -- "$abs" "$root/files/$name"
      rc=$?
      set -e
    else
      # Different filesystem and no usable trash over there: a real transfer,
      # so it gets a progress percentage like any other rsync-backed move.
      set +e
      rsync --archive --hard-links --remove-source-files \
        --info=progress2 --outbuf=L --out-format='FCTFILE %f' \
        "$abs" "$root/files/$name" 2>&1 | fct_cr_to_nl | fct_progress_rsync
      rc="''${PIPESTATUS[0]}"
      set -e
      if [ "$rc" -eq 0 ] && [ -d "$abs" ]; then
        find "$abs" -depth -type d -empty -delete 2>/dev/null || true
      fi
    fi

    if [ "$rc" -eq 0 ]; then
      fct_finish_ok 1 "$size"
      if [ "$FCT_VERBOSE" = 1 ]; then
        printf "removed '%s' (to trash)\n" "$target"
      fi
      return 0
    fi

    rm -f "$info_path" 2>/dev/null || true
    fct_finish_fail "Moving $abs into the trash at $root failed with exit code $rc."
    printf "fct-rm: cannot trash '%s'\n" "$target" >&2
    return 1
  }

  # --- main loop -------------------------------------------------------------

  if [ "$PURGE" = 1 ]; then
    # An explicit, deliberate permanent delete. Still logged.
    declare -a RM_FLAGS=()
    if [ "$RECURSIVE" = 1 ]; then RM_FLAGS+=("-r"); fi
    if [ "$FORCE" = 1 ]; then RM_FLAGS+=("-f"); fi
    if [ "$EMPTY_DIR" = 1 ]; then RM_FLAGS+=("-d"); fi
    if [ "$FCT_VERBOSE" = 1 ]; then RM_FLAGS+=("-v"); fi

    if fct_is_dry_run; then
      fct_dry_translated rm "''${RM_FLAGS[@]}" -- "''${OPERANDS[@]}"
    fi

    fct_begin rm "$(fct_abspath "''${OPERANDS[0]}")" "(permanently deleted)"
    set +e
    command rm "''${RM_FLAGS[@]}" -- "''${OPERANDS[@]}"
    RC=$?
    set -e
    if [ "$RC" -eq 0 ]; then
      fct_finish_ok "''${#OPERANDS[@]}"
    else
      fct_finish_fail "Permanently deleting ''${OPERANDS[0]} failed; rm exited $RC."
    fi
    exit "$RC"
  fi

  if fct_is_dry_run; then
    printf 'TRASH: %s -> %s\n' "''${OPERANDS[*]}" "$TRASH_HOME/files"
    exit 0
  fi

  if [ "$INTERACTIVE" = once ] && [ "''${#OPERANDS[@]}" -gt 3 ]; then
    confirm "fct-rm: trash ''${#OPERANDS[@]} arguments?" || exit 0
  fi

  for target in "''${OPERANDS[@]}"; do
    # rm -rf / stays refused whatever --no-preserve-root claims. Nothing about
    # fct's trash makes that operation any more survivable.
    case "$(realpath -s -m -- "$target")" in
      /) printf 'fct-rm: refusing to remove /\n' >&2; STATUS=1; continue ;;
    esac

    if [ ! -e "$target" ] && [ ! -L "$target" ]; then
      if [ "$FORCE" = 0 ]; then
        printf "fct-rm: cannot remove '%s': No such file or directory\n" "$target" >&2
        STATUS=1
      fi
      continue
    fi

    if [ -d "$target" ] && [ ! -L "$target" ]; then
      if [ "$RECURSIVE" = 0 ]; then
        if [ "$EMPTY_DIR" = 1 ]; then
          if [ -n "$(find "$target" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]; then
            printf "fct-rm: cannot remove '%s': Directory not empty\n" "$target" >&2
            STATUS=1
            continue
          fi
        else
          printf "fct-rm: cannot remove '%s': Is a directory\n" "$target" >&2
          STATUS=1
          continue
        fi
      fi
    fi

    if [ "$INTERACTIVE" = always ]; then
      confirm "fct-rm: trash '$target'?" || continue
    fi

    trash_one "$target" || STATUS=1
  done

  exit "$STATUS"
''
