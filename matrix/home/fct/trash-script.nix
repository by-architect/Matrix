# fct-trash — list, restore or empty what fct-rm put in the trash.
# Returns the script text; file-ops.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-trash — inspect and undo what fct-rm did, from the terminal.
  #
  # Reads the same FreeDesktop trash directories Nautilus does, so the two agree
  # on what is in the bin: the home trash plus any .Trash-$UID that fct-rm
  # created on another mounted filesystem.
  #
  #   fct-trash                       show this help
  #   fct-trash list                  every trashed entry, newest first
  #   fct-trash restore <n|name>      put entry <n> back where it came from
  #   fct-trash empty [--older-than <days>d]
  #                                   permanently delete everything, or only
  #                                   entries trashed more than <days> ago
  # ---------------------------------------------------------------------------

  FCT_SERVICE="trash"

  TRASH_HOME="''${XDG_DATA_HOME:-$HOME/.local/share}/Trash"
  UID_NUM="$(id -u)"

  usage() { help_output; }

  urldecode() {
    local s="''${1//+/ }"
    printf '%b' "''${s//%/\\x}"
  }

  # Every trash root this user can see: the home one, plus a .Trash-$UID on any
  # currently mounted filesystem (that is where fct-rm puts things deleted from
  # an external drive).
  trash_roots() {
    local target
    if [ -d "$TRASH_HOME/info" ]; then
      printf '%s\n' "$TRASH_HOME"
    fi
    df --output=target 2>/dev/null | tail -n +2 | while IFS= read -r target; do
      if [ -d "$target/.Trash-$UID_NUM/info" ]; then
        printf '%s\n' "$target/.Trash-$UID_NUM"
      fi
    done
  }

  # One TSV row per entry: date <TAB> root <TAB> name <TAB> original-path
  collect() {
    local root info name date_str path_enc path
    while IFS= read -r root; do
      [ -n "$root" ] || continue
      for info in "$root"/info/*.trashinfo; do
        [ -e "$info" ] || continue
        name="$(basename -- "$info")"
        name="''${name%.trashinfo}"
        date_str="$(grep -m1 '^DeletionDate=' "$info" 2>/dev/null || true)"
        date_str="''${date_str#DeletionDate=}"
        path_enc="$(grep -m1 '^Path=' "$info" 2>/dev/null || true)"
        path_enc="''${path_enc#Path=}"
        path="$(urldecode "$path_enc")"
        # A relative Path belongs to a filesystem-local trash; make it absolute
        # again against that filesystem's mount point.
        case "$path" in
          /*) ;;
          *) path="''${root%"/.Trash-$UID_NUM"}/$path" ;;
        esac
        printf '%s\t%s\t%s\t%s\n' "''${date_str:-unknown}" "$root" "$name" "$path"
      done
    done < <(trash_roots) | sort -r
  }

  cmd_list() {
    local -a rows=()
    local row n=0 date_str path
    while IFS= read -r row; do
      [ -n "$row" ] || continue
      rows+=("$row")
    done < <(collect)

    if [ "''${#rows[@]}" -eq 0 ]; then
      note "Trash is empty."
      return 0
    fi

    table_begin "trash"
    table_columns "#" deleted "original path"
    table_align r l l
    for row in "''${rows[@]}"; do
      n=$((n + 1))
      IFS=$'\t' read -r date_str _ _ path <<< "$row"
      table_row "$(cell accent "$n")" "$(cell dim "$date_str")" "$path"
    done
    table_end
  }

  cmd_restore() {
    local want="$1"
    local -a rows=()
    local row n=0 chosen=""

    while IFS= read -r row; do
      [ -n "$row" ] || continue
      rows+=("$row")
    done < <(collect)

    for row in "''${rows[@]}"; do
      n=$((n + 1))
      IFS=$'\t' read -r _ _ name _ <<< "$row"
      if [ "$want" = "$n" ] || [ "$want" = "$name" ]; then
        chosen="$row"
        break
      fi
    done

    if [ -z "$chosen" ]; then
      printf '%sfct-trash: no trash entry matching %s%s\n' "$C_ERROR" "$want" "$C_RESET" >&2
      return 1
    fi

    local root name path
    IFS=$'\t' read -r _ root name path <<< "$chosen"

    if [ -e "$path" ] || [ -L "$path" ]; then
      printf '%sfct-trash: %s already exists; not overwriting it%s\n' "$C_ERROR" "$path" "$C_RESET" >&2
      return 1
    fi

    mkdir -p "$(dirname -- "$path")"

    fct_begin trash-restore "$root/files/$name" "$path" "$name"
    set +e
    command mv -f -- "$root/files/$name" "$path"
    local rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
      fct_finish_fail "Restoring $name from the trash to $path failed; mv exited $rc."
      return "$rc"
    fi
    rm -f "$root/info/$name.trashinfo"
    fct_finish_ok 1
    printf '%srestored%s %s\n' "$C_SUCCESS" "$C_RESET" "$path"
  }

  cmd_empty() {
    local older_days=""
    case "''${1:-}" in
      "") ;;
      --older-than)
        shift
        older_days="''${1:-}"
        older_days="''${older_days%d}"
        ;;
      --older-than=*)
        older_days="''${1#--older-than=}"
        older_days="''${older_days%d}"
        ;;
      *)
        printf 'Usage: fct-trash empty [--older-than <days>d]\n' >&2
        return 1
        ;;
    esac

    case "$older_days" in
      ''' | *[!0-9]*)
        if [ -n "$older_days" ]; then
          printf 'fct-trash: --older-than wants a number of days, e.g. 30d\n' >&2
          return 1
        fi
        ;;
    esac

    local root count=0
    while IFS= read -r root; do
      [ -n "$root" ] || continue
      local info name
      for info in "$root"/info/*.trashinfo; do
        [ -e "$info" ] || continue
        if [ -n "$older_days" ]; then
          # -mtime on the info file, which was written the moment the entry was
          # trashed, so it is the deletion date whatever the file's own age is.
          if [ -z "$(find "$info" -maxdepth 0 -mtime "+$older_days" -print 2>/dev/null)" ]; then
            continue
          fi
        fi
        name="$(basename -- "$info")"
        name="''${name%.trashinfo}"
        command rm -rf -- "$root/files/$name"
        command rm -f -- "$info"
        count=$((count + 1))
      done
    done < <(trash_roots)

    fct_begin trash-empty "$TRASH_HOME" "(permanently deleted)" "empty"
    fct_finish_ok "$count"
    printf '%spermanently deleted%s %s entr%s\n' \
      "$C_SUCCESS" "$C_RESET" "$count" "$([ "$count" = 1 ] && echo y || echo ies)"
  }

  # -h after a command explains that command (`fct-trash restore -h`) rather
  # than being taken for the entry to restore.
  if help_wanted "$@"; then help_output "$@"; exit 0; fi

  case "''${1:-}" in
    "") usage ;;
    list) cmd_list ;;
    restore)
      shift
      if [ $# -eq 0 ]; then
        printf 'Usage: fct-trash restore <n|name>\n' >&2
        exit 1
      fi
      cmd_restore "$1"
      ;;
    empty) shift; cmd_empty "$@" ;;
    help) shift; help_output "$@" ;;
    *)
      printf 'Unknown fct-trash command: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
  esac
''
