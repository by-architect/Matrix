# The fct shim: one small bash program, linked as cp, mv, rm, rsync, scp,
# curl, wget, aria2c and git in the shim folder (everywhere.nix), and found
# before the real commands on PATH.
#
# It never changes what the command does. It runs the real one with the same
# arguments, input and output, exits with its exact status, and then — in the
# background, so the caller never waits — has fct-note write one record.
# Calls that only touch throwaway places (/tmp, caches, the runtime folder)
# are not logged at all and cost one extra exec. For git only `git clone` is
# logged; every other git command is handed straight to git.
#
# Kept outside printer.mkApp on purpose: this runs on every cp any program
# makes, so it must start fast and must not drag the printer library along.
{ notePath, ignore }:

''
  name="''${0##*/}"

  # The real command: the next one on PATH that is not in a shim folder. Each
  # shim folder holds a .fct-shims marker, so a symlinked and a store path to
  # the same folder are both skipped.
  real=""
  IFS=: read -r -a fct_path <<< "''${PATH:-}"
  for fct_dir in "''${fct_path[@]}"; do
    [ -n "$fct_dir" ] || continue
    [ -e "$fct_dir/.fct-shims" ] && continue
    if [ -x "$fct_dir/$name" ] && [ ! -d "$fct_dir/$name" ]; then
      real="$fct_dir/$name"
      break
    fi
  done
  if [ -z "$real" ]; then
    printf '%s: command not found\n' "$name" >&2
    exit 127
  fi

  # Off: switched off by hand, already inside fct (its own wrappers and
  # fct-note set FCT_SHIM_ACTIVE), or root, whose files are not this log's.
  if [ -n "''${FCT_DISABLE:-}" ] || [ -n "''${FCT_SHIM_ACTIVE:-}" ] || [ "''${EUID:-0}" = 0 ]; then
    exec "$real" "$@"
  fi

  # git: only `clone` is worth a record — it is the one git command that makes
  # a whole folder of files appear. Every other call (the dozens a prompt, an
  # editor or a build makes) goes straight to git, decided from the first word
  # or two. Global options that take a value are stepped over to find the
  # command: `git -C dir clone …` is still a clone.
  if [ "$name" = git ]; then
    fct_skip=0
    fct_clone=0
    for a in "$@"; do
      if [ "$fct_skip" = 1 ]; then fct_skip=0; continue; fi
      case "$a" in
        -C | -c | --git-dir | --work-tree | --namespace | --super-prefix) fct_skip=1 ;;
        -*) ;;
        clone) fct_clone=1; break ;;
        *) break ;;
      esac
    done
    [ "$fct_clone" = 1 ] || exec "$real" "$@"
  fi

  # Places whose changes nobody wants in the history.
  fct_ignore=(
    /tmp /var/tmp /run /dev /proc /sys /nix
    ''${XDG_RUNTIME_DIR:+"$XDG_RUNTIME_DIR"}
    ''${TMPDIR:+"$TMPDIR"}
    "''${HOME:-/nonexistent}/.cache"
    ${ignore}
  )

  fct_ignored() {
    local p="$1" i
    case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
    for i in "''${fct_ignore[@]}"; do
      [ -n "$i" ] || continue
      if [ "$p" = "$i" ] || [ "''${p#"$i"/}" != "$p" ]; then return 0; fi
    done
    return 1
  }

  # Worth a record? Only when at least one path it names (or the folder a
  # download lands in) is outside the ignored places. A curl that writes to
  # its output, a --help, a --version: never.
  fct_worth=0
  fct_check() {
    case "$1" in
      *://*) return 0 ;;                   # a URL, not a path
      *:*) case "$1" in /*|./*|../*) ;; *) fct_worth=1; return 0 ;; esac ;;  # host:path
    esac
    fct_ignored "$1" || fct_worth=1
  }

  case "$name" in
    cp|mv|rm|rsync|scp)
      # Short options that take the next word as their value, per command.
      case "$name" in
        cp|mv) fct_valued=" -t -S " ;;
        rsync) fct_valued=" -e -f -T " ;;
        scp) fct_valued=" -P -i -o -F -c -l -S -J -D " ;;
        *) fct_valued=" " ;;
      esac
      fct_skip=0
      for a in "$@"; do
        if [ "$fct_skip" = 1 ]; then fct_skip=0; continue; fi
        case "$a" in
          --help|--version) fct_worth=0; break ;;
          --) ;;
          --*) ;;
          -?*) [ "''${fct_valued#* "$a" }" = "$fct_valued" ] || fct_skip=1 ;;
          *) fct_check "$a" ;;
        esac
      done
      # -t DIR / --target-directory=DIR name the destination as an option.
      for a in "$@"; do
        case "$a" in --target-directory=*) fct_check "''${a#*=}" ;; esac
      done
      ;;
    curl)
      fct_next=0
      for a in "$@"; do
        if [ "$fct_next" = 1 ]; then
          fct_next=0
          [ "$a" = - ] || fct_check "$a"
          continue
        fi
        case "$a" in
          -o|--output) fct_next=1 ;;
          --output=*) [ "''${a#*=}" = - ] || fct_check "''${a#*=}" ;;
          -O|--remote-name|--remote-name-all) fct_check "$PWD" ;;
          --*) ;;
          -*o) fct_next=1 ;;                 # -fsSLo FILE
          -*O*) fct_check "$PWD" ;;
        esac
      done
      ;;
    wget)
      fct_worth=1
      fct_next=0
      for a in "$@"; do
        if [ "$fct_next" = 1 ]; then
          fct_next=0
          if [ "$a" = - ]; then fct_worth=0; break; fi
          continue
        fi
        case "$a" in
          --spider|--help|--version|-O-|-qO-|--output-document=-) fct_worth=0; break ;;
          -O|-qO|--output-document) fct_next=1 ;;
        esac
      done
      [ "$fct_worth" = 0 ] || { fct_worth=0; fct_check "$PWD"; }
      ;;
    aria2c)
      fct_check "$PWD"
      ;;
    git)
      # The folder the clone makes: the second word after the repository if
      # one was given, otherwise the repository's own name — git's rule —
      # inside -C's folder when that was used. A clone into a cache (Go and
      # pub fetch dependencies with git) is skipped like any other.
      fct_cdir="" fct_prev="" fct_seen=0 fct_end=0
      fct_words=()
      for a in "$@"; do
        if [ -n "$fct_prev" ]; then
          if [ "$fct_prev" = -C ]; then
            case "$a" in /*) fct_cdir="$a" ;; *) fct_cdir="''${fct_cdir:+$fct_cdir/}$a" ;; esac
          fi
          fct_prev=""
          continue
        fi
        if [ "$fct_seen" = 0 ]; then
          case "$a" in
            -C | -c | --git-dir | --work-tree | --namespace | --super-prefix) fct_prev="$a" ;;
            clone) fct_seen=1 ;;
          esac
          continue
        fi
        if [ "$fct_end" = 1 ]; then fct_words+=("$a"); continue; fi
        case "$a" in
          --) fct_end=1 ;;
          -o | -b | -u | -c | -j | --origin | --branch | --upload-pack | --reference \
            | --reference-if-able | --separate-git-dir | --depth | --shallow-since \
            | --shallow-exclude | --config | --server-option | --jobs | --template \
            | --bundle-uri | --ref-format | --filter) fct_prev="$a" ;;
          -*) ;;
          *) fct_words+=("$a") ;;
        esac
      done
      fct_dest=""
      if [ "''${#fct_words[@]}" -ge 2 ]; then
        fct_dest="''${fct_words[1]}"
      elif [ "''${#fct_words[@]}" -eq 1 ]; then
        fct_dest="''${fct_words[0]%/}"
        fct_dest="''${fct_dest%/.git}"
        fct_dest="''${fct_dest##*[/:]}"
        fct_dest="''${fct_dest%.git}"
        fct_dest="''${fct_dest%.bundle}"
      fi
      if [ -n "$fct_dest" ]; then
        case "$fct_dest" in
          /*) ;;
          *) [ -z "$fct_cdir" ] || fct_dest="$fct_cdir/$fct_dest" ;;
        esac
        fct_check "$fct_dest"
      fi
      ;;
  esac

  if [ "$fct_worth" = 0 ]; then
    exec "$real" "$@"
  fi

  # Who ran it, read now: a short script is often gone before fct-note
  # starts. For an interpreter (a bash script, python, env) the script's own
  # name says more than "bash". mapfile is a builtin, so this costs no fork.
  fct_caller="unknown"
  if mapfile -d "" -t fct_argv < "/proc/$PPID/cmdline" 2>/dev/null && [ "''${#fct_argv[@]}" -gt 0 ]; then
    fct_caller="''${fct_argv[0]##*/}"
    fct_caller="''${fct_caller#-}"
    case "$fct_caller" in
      bash|sh|zsh|dash|env|python|python3*|perl|node|ruby)
        for w in "''${fct_argv[@]:1}"; do
          case "$w" in -*) continue ;; esac
          fct_caller="''${w##*/}"
          break
        done
        ;;
    esac
  fi

  "$real" "$@"
  fct_rc=$?

  # Detached and silent: the caller gets its exit status now, and a script
  # reading this command's output through a pipe is not held open by fct-note.
  FCT_SHIM_ACTIVE=1 "${notePath}" "$name" "$fct_rc" "$PPID" "$fct_caller" "$PWD" -- "$@" \
    </dev/null >/dev/null 2>&1 &

  exit "$fct_rc"
''
