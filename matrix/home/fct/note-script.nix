# fct-note — writes the record for a command the fct shim (shim-script.nix)
# let through: what ran, on which paths, who ran it, and how it ended.
# Returns the script text; everywhere.nix builds it.
#
#   fct-note <command> <exit status> <caller pid> <caller> <folder> -- <arguments...>
#
# Started in the background by the shim after the real command finished, so
# nothing here can slow down or change the command itself.
{ ... }:

''
  # Never through the shims again: everything below calls cp/mv/rm itself.
  export FCT_SHIM_ACTIVE=1

  # Only before the "--": everything after it is the command's own arguments,
  # and a `cp -h` that went through a shim is still a record to write.
  if help_wanted "$@"; then help_output; exit 0; fi

  if [ $# -lt 6 ] || [ "$6" != "--" ]; then
    help_output >&2
    exit 2
  fi
  cmd="$1" rc="$2" caller_pid="$3" caller="$4" dir="$5"
  shift 6
  cd "$dir" 2>/dev/null || true

  # --- rate limit ------------------------------------------------------------
  # A build or a sync loop can run cp thousands of times a minute. Past the
  # limit, records are counted instead of written, and the first one skipped
  # says so — the same rule fct-watch follows.
  limit_dir="''${XDG_RUNTIME_DIR:-/tmp}/matrix/fct-note"
  mkdir -p "$limit_dir" 2>/dev/null || true
  minute="$(( $(date +%s) / 60 ))"
  counter="$limit_dir/$minute"
  printf x >> "$counter" 2>/dev/null || true
  count="$(stat -c %s "$counter" 2>/dev/null || echo 0)"
  if [ "$count" -eq 1 ]; then
    # First record of a new minute: drop the old counters.
    find "$limit_dir" -type f ! -name "$minute" -delete 2>/dev/null || true
  fi
  if [ "$count" -gt "$FCT_NOTE_LIMIT" ]; then
    if [ "$count" -eq $((FCT_NOTE_LIMIT + 1)) ]; then
      log_output --journal --tag "$FCT_LOG_TAG" --host "$FCT_HOST" \
        --service fct --command "$cmd" --status warn --name "rate limit" \
        --log "More than $FCT_NOTE_LIMIT commands this minute; the rest of this minute is not logged." \
        2>/dev/null || true
    fi
    exit 0
  fi

  # --- what it touched -------------------------------------------------------
  abs() {
    case "$1" in
      /*|*://*) printf '%s' "$1" ;;
      *:*) printf '%s' "$1" ;;               # host:path stays as it was typed
      *) printf '%s/%s' "$PWD" "$1" ;;
    esac
  }

  declare -a operands=()
  out=""
  next=""
  ended=0
  for a in "$@"; do
    if [ -n "$next" ]; then
      [ "$next" = out ] && out="$a"
      next=""
      continue
    fi
    if [ "$ended" = 1 ]; then operands+=("$a"); continue; fi
    case "$cmd:$a" in
      *:--) ended=1 ;;
      cp:-t|mv:-t) next=out ;;
      cp:--target-directory=*|mv:--target-directory=*) out="''${a#*=}" ;;
      cp:-S|mv:-S|rsync:-e|rsync:-f|rsync:-T) next=skip ;;
      scp:-P|scp:-i|scp:-o|scp:-F|scp:-c|scp:-l|scp:-S|scp:-J|scp:-D) next=skip ;;
      curl:-o|curl:--output|wget:-O|wget:-qO|wget:--output-document|aria2c:-o|aria2c:-d|aria2c:--dir) next=out ;;
      curl:--output=*|wget:--output-document=*|aria2c:--dir=*|aria2c:--out=*) out="''${a#*=}" ;;
      curl:--*|wget:--*) ;;
      curl:-*o) next=out ;;
      *:-*) ;;
      *) operands+=("$a") ;;
    esac
  done

  source="" target="" total="''${#operands[@]}"
  record_command="$cmd"
  case "$cmd" in
    git)
      # Only `git clone` reaches here (the shim lets every other git command
      # straight through). Recorded the way fct-git-clone records one, so a
      # clone looks the same whether it was typed or run by a script: command
      # git-clone, the repository as source, the folder it made as target.
      cdir="" prev="" seen=0 ended=0
      operands=()
      for a in "$@"; do
        if [ -n "$prev" ]; then
          if [ "$prev" = -C ]; then
            case "$a" in /*) cdir="$a" ;; *) cdir="''${cdir:+$cdir/}$a" ;; esac
          fi
          prev=""
          continue
        fi
        if [ "$seen" = 0 ]; then
          case "$a" in
            -C | -c | --git-dir | --work-tree | --namespace | --super-prefix) prev="$a" ;;
            clone) seen=1 ;;
          esac
          continue
        fi
        if [ "$ended" = 1 ]; then operands+=("$a"); continue; fi
        case "$a" in
          --) ended=1 ;;
          -o | -b | -u | -c | -j | --origin | --branch | --upload-pack | --reference \
            | --reference-if-able | --separate-git-dir | --depth | --shallow-since \
            | --shallow-exclude | --config | --server-option | --jobs | --template \
            | --bundle-uri | --ref-format | --filter) prev="$a" ;;
          -*) ;;
          *) operands+=("$a") ;;
        esac
      done
      record_command="git-clone"
      total=""
      if [ "''${#operands[@]}" -gt 0 ]; then
        source="''${operands[0]}"
        if [ "''${#operands[@]}" -ge 2 ]; then
          dest="''${operands[1]}"
        else
          dest="''${source%/}"
          dest="''${dest%/.git}"
          dest="''${dest##*[/:]}"
          dest="''${dest%.git}"
          dest="''${dest%.bundle}"
        fi
        case "$dest" in
          /*) target="$dest" ;;
          *)
            if [ -n "$cdir" ]; then
              case "$cdir" in /*) target="$cdir/$dest" ;; *) target="$PWD/$cdir/$dest" ;; esac
            else
              target="$PWD/$dest"
            fi
            ;;
        esac
      fi
      ;;
    cp|mv|rsync|scp)
      if [ -n "$out" ]; then
        target="$(abs "$out")"
        [ "$total" -gt 0 ] && source="$(abs "''${operands[0]}")"
      elif [ "$total" -ge 2 ]; then
        source="$(abs "''${operands[0]}")"
        target="$(abs "''${operands[$((total - 1))]}")"
        total=$((total - 1))
      elif [ "$total" -eq 1 ]; then
        source="$(abs "''${operands[0]}")"
      fi
      ;;
    rm)
      [ "$total" -gt 0 ] && source="$(abs "''${operands[0]}")"
      ;;
    curl|wget|aria2c)
      [ "$total" -gt 0 ] && source="''${operands[0]}"
      if [ -n "$out" ]; then target="$(abs "$out")"; else target="$PWD"; fi
      total=1
      ;;
  esac
  record_name="$(basename -- "''${source:-$target}" 2>/dev/null || printf '%s' "$cmd")"

  # --- who ran it ------------------------------------------------------------
  # The caller's name comes from the shim, which read it while the caller
  # was still alive. The unit is inherited, so this process's own is the same.
  unit="$(sed -n 's|^0::.*/||p' /proc/self/cgroup 2>/dev/null | head -n 1)"

  cmdline="$cmd"
  for a in "$@"; do cmdline="$cmdline $a"; done
  if [ "''${#cmdline}" -gt 300 ]; then cmdline="''${cmdline:0:300}..."; fi

  if [ "$rc" -eq 0 ]; then
    status=success
    message="Run by $caller''${unit:+ in $unit}. Command: $cmdline"
  else
    status=fail
    message="$cmd exited $rc. Run by $caller''${unit:+ in $unit}. Command: $cmdline"
  fi

  log_output --journal --tag "$FCT_LOG_TAG" \
    --host "$FCT_HOST" \
    --service fct \
    --command "$record_command" \
    --status "$status" \
    --name "$record_name" \
    --source "$source" \
    --target "$target" \
    --total "$total" \
    --data "via=shim caller=$caller pid=$caller_pid unit=\"$unit\" exit=$rc" \
    --log "$message" 2>/dev/null || true
''
