# The caller only starts the worker and follows its file. A remote host
# does both locally so losing SSH has the same effect as stopping tail.
{ ... }:
''
  # A private tmux server keeps the worker independent of the user's
  # tmux config and clients.
  build_tmux() {
    TMUX="" tmux -S "$BUILD_DIR/worker.sock" -f /dev/null "$@"
  }

  build_pid() {
    build_tmux display-message -p -t matrix: '#{pane_pid}' 2>/dev/null || true
  }

  follow_build() {
    local action="$1" host="$2" phone="$3" origin="$4"
    local log pid rc kind=build
    BUILD_DIR="$HOME/.local/state/matrix/builds"
    umask 077
    mkdir -p "$BUILD_DIR"

    # Serialize only the decision to start or join. The session belongs to
    # the worker, not to this lock or any of the log readers.
    exec 9>>"$BUILD_DIR/start.lock"
    flock 9
    pid="$(build_pid)"
    if [[ -n $pid ]]; then
      # Following a successful build would make the timer count it as a
      # cleanup. Let it check the disk again after the job finishes.
      if [[ $action == clean && $origin == local && ''${MATRIX_AUTO_CLEAN:-} == 1 ]]; then
        echo "Matrix is busy on $CURRENT_HOST. Deferring automatic cleanup."
        return 75
      fi
      read -r log < "$BUILD_DIR/current"
      echo "Matrix is already working on $CURRENT_HOST. Following the running job."
    else
      if [[ $action == clean ]]; then kind=clean; fi
      if [[ $action == security-update ]]; then kind=security; fi
      log="$BUILD_DIR/$kind-$(date -u +%Y%m%dT%H%M%S.%NZ)-$host.log"
      : > "$log"
      printf '%s\n' "$log" > "$BUILD_DIR/current"

      build_tmux new-session -d -s matrix -c "$HOME" \
        "$BUILD_WORKER" "$action" "$host" "$phone" "$log" "$origin" 9>&-
      pid="$(build_pid)"
    fi
    exec 9>&-
    echo "Following $log on $CURRENT_HOST. Ctrl+C stops watching."
    if [[ -n $pid ]]; then
      tail -n 80 --pid="$pid" -s 0.2 -f -- "$log"
    else
      # A very short job can finish before tmux answers.
      tail -n 80 -- "$log"
    fi
    if [[ ! -s $log.status ]] || ! read -r rc < "$log.status" || [[ ! $rc =~ ^[0-9]+$ ]]; then
      fail "The Matrix job on $CURRENT_HOST stopped without a result. Check $log."
      return 1
    fi
    return "$rc"
  }

  cmd_build() {
    # On the destination of an SSH request, host also equals CURRENT_HOST.
    # Keep the origin explicit so only a local clean empties the user's Trash.
    local origin="$1"
    shift
    local action="$1" host="''${2:-$CURRENT_HOST}" phone="" ip port user system adb
    if [[ $# -gt 3 || ! $host =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
      fail "Usage: matrix $action [host]"
      return 2
    fi
    if [[ $host != "$CURRENT_HOST" ]]; then
      if ! IFS=$'\t' read -r system ip port user adb < <(
        jq -er --arg h "$host" '.[$h] | select(. != null) |
          [.system, .ip, .port, .user, (.adbPort // "")] | @tsv' "$BUILD_TARGETS"
      ); then
        fail "Unknown host or access denied from $CURRENT_HOST: $host"
        return 2
      fi
      case "$system" in
        nixos)
          if [[ $# == 2 ]]; then
            exec ssh -nT "''${SSH_OPTS[@]}" -p "$port" "$user@$ip" \
              "matrix --on-host $host $action"
          fi
          ;;
        android)
          if [[ $action != build || ( $# == 3 && ! $3 =~ ^adb(:[a-zA-Z0-9._:-]+)?$ ) ]]; then
            fail "Usage: matrix build $host [adb|adb:<serial>]"
            return 2
          fi
          phone="$host"
          if [[ -n $adb ]]; then phone="adb:$ip:$adb"; fi
          phone="''${3:-$phone}"
          ;;
        *)
          fail "$host does not run NixOS."
          return 2
          ;;
      esac
    fi
    if [[ $# == 3 && -z $phone ]]; then
      fail "Usage: matrix $action [host]"
      return 2
    fi
    follow_build "$action" "$host" "$phone" "$origin"
  }
''
