# The `fct-watch-rules` script: loads or removes fct-watch's kernel audit
# rules. default.nix supplies KEY, WATCH_DIRS and SKIP_DIRS.
#
# Every rule carries the key, so `auditctl -D -k fct-watch` removes exactly
# these rules and never anyone else's.
{ ... }:

''
  # Changes that leave or enter a folder: renames and hard links. Never
  # skipped in the kernel, so a file moved out of a skipped folder into a
  # watched one still shows up.
  MOVES="rename,renameat,renameat2,link,linkat"
  # Everything else that makes or removes a name. open/openat are separate
  # rules below: they only count when O_CREAT (0x40) is set, and the flags
  # sit in a different argument for each.
  OTHERS="unlink,unlinkat,rmdir,mkdir,mkdirat,symlink,symlinkat,creat,openat2"

  remove_rules() {
    auditctl -D -k "$KEY" >/dev/null 2>&1 || true
  }

  # The kernel needs the real folder: it watches the folder itself (its
  # inode), so a symlink would be watched instead of what it points to.
  real_dir() {
    [ -d "$1" ] && readlink -f -- "$1"
  }

  add_rules() {
    local dir real arch loaded watched=0

    # Start clean, so a restart never doubles the rules.
    remove_rules

    # "never" rules must come first: the kernel uses the first rule that
    # matches.
    for dir in "''${SKIP_DIRS[@]}"; do
      real="$(real_dir "$dir")" || continue
      for arch in b64 b32; do
        auditctl -a never,exit -F arch="$arch" -S "$OTHERS,open,openat" \
          -F dir="$real" -k "$KEY" >/dev/null \
          || echo "fct-watch: could not skip $dir in the kernel; it is still skipped in the log"
      done
    done

    for dir in "''${WATCH_DIRS[@]}"; do
      if ! real="$(real_dir "$dir")"; then
        echo "fct-watch: not watching $dir: it does not exist"
        continue
      fi
      loaded=0
      for arch in b64 b32; do
        if auditctl -a always,exit -F arch="$arch" -S "$MOVES,$OTHERS" \
             -F dir="$real" -F success=1 -k "$KEY" >/dev/null \
          && auditctl -a always,exit -F arch="$arch" -S open -F 'a1&0x40' \
             -F dir="$real" -F success=1 -k "$KEY" >/dev/null \
          && auditctl -a always,exit -F arch="$arch" -S openat -F 'a2&0x40' \
             -F dir="$real" -F success=1 -k "$KEY" >/dev/null; then
          loaded=1
        else
          echo "fct-watch: could not load the $arch rules for $dir"
        fi
      done
      if [ "$loaded" -eq 1 ]; then
        watched=$((watched + 1))
        echo "fct-watch: watching $dir"
      fi
    done

    if [ "$watched" -eq 0 ]; then
      echo "fct-watch: no folder could be watched" >&2
      exit 1
    fi
  }

  # Before anything runs: add and remove change the kernel's audit rules, so
  # `fct-watch-rules add -h` has to explain add rather than do it.
  if help_wanted "$@"; then help_output "$@"; exit 0; fi

  case "''${1:-}" in
    add) add_rules ;;
    remove) remove_rules ;;
    "") help_output ;;
    help) shift; help_output "$@" ;;
    *) fail "unknown command: $1"; help_output >&2; exit 2 ;;
  esac
''
