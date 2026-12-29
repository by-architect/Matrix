# The caller only starts the worker and follows its file. A remote host
# does both locally so losing SSH has the same effect as stopping tail.
{ ... }:
''
  # One main job runs at a time. A cleanup requested during a build gets a
  # worker of its own, with its own terminal and record of the current log.
  use_worker() {
    BUILD_SOCKET="$BUILD_DIR/worker.sock" BUILD_CURRENT="$BUILD_DIR/current"
    if [[ $1 == clean ]]; then
      BUILD_SOCKET="$BUILD_DIR/clean.sock" BUILD_CURRENT="$BUILD_DIR/current-clean"
    fi
  }

  # A private tmux server keeps the worker independent of the user's
  # tmux config and clients.
  build_tmux() {
    TMUX="" tmux -S "$BUILD_SOCKET" -f /dev/null "$@"
  }

  build_pid() {
    build_tmux display-message -p -t matrix: '#{pane_pid}' 2>/dev/null || true
  }

  # Failed jobs stand out in the terminal. The saved log stays plain text.
  show_log() {
    if [[ -n $C_ERROR ]]; then
      sed -u -E "s/^matrix .* finished \(exit [1-9][0-9]*\)$/$C_ERROR&$C_RESET/"
    else
      cat
    fi
  }

  # Print the newest saved log of one kind of job. Never start or join one.
  last_log() {
    local action="$1" target="$2" kind=build i log first worker running=""
    local -a logs
    BUILD_DIR="$HOME/.local/state/matrix/builds"
    if [[ $action == clean ]]; then kind=clean; fi
    if [[ $action == security-update ]]; then kind=security; fi
    # UTC names sort in start order. Builds and updates share a name, so
    # the first line of each log tells them apart.
    logs=("$BUILD_DIR/$kind"-*.log)
    for (( i = ''${#logs[@]} - 1; i >= 0; i-- )); do
      log="''${logs[i]}" first=""
      if [[ -f $log ]]; then read -r first < "$log" || true; fi
      if [[ $first != "matrix $action "*" started at "* ]]; then continue; fi
      if [[ -n $target && $first != "matrix $action $target started at "* ]]; then continue; fi
      for worker in main clean; do
        use_worker "$worker"
        if [[ -n $(build_pid) ]]; then read -r running < "$BUILD_CURRENT" || true; fi
        if [[ $running == "$log" ]]; then break; fi
      done
      echo "Showing $log on $CURRENT_HOST."
      show_log < "$log"
      if [[ $running == "$log" ]]; then
        echo "This job is still running. To follow it, run the command without --log."
      fi
      return 0
    done
    fail "No saved matrix $action log''${target:+ for $target} on $CURRENT_HOST."
    return 1
  }

  # Nixup prints this before it sends the new configuration to the phone.
  # Its files wait in a separate folder first, so a key press that arrives
  # just after this line still cannot interrupt the phone's own changes.
  phone_changing() {
    [[ $1 != "$CURRENT_HOST" ]] && grep -qxF "== Sending it to the phone" "$2"
  }

  # Press Ctrl+C in the worker's private terminal. Unlike a signal from this
  # user, that also reaches the build that sudo runs as root. The worker
  # then cleans up and its file locks end with it.
  stop_build() {
    local action="$1" target="$2" option="$3"
    local log="" running="" host="" pid="" rc="" refused="" worker
    local -a workers=(main clean)
    BUILD_DIR="$HOME/.local/state/matrix/builds"
    umask 077
    mkdir -p "$BUILD_DIR"

    # Keep new jobs waiting until this one is gone.
    exec 9>>"$BUILD_DIR/start.lock"
    flock 9
    if [[ $action == clean ]]; then workers=(clean main); fi
    for worker in "''${workers[@]}"; do
      use_worker "$worker"
      pid="$(build_pid)"
      if [[ -n $pid ]]; then break; fi
    done
    if [[ -z $pid ]]; then
      echo "Nothing to stop. No Matrix job is running on $CURRENT_HOST."
      return 0
    fi
    { read -r log; read -r running; read -r host; } < "$BUILD_CURRENT" || true
    if [[ -z $host ]]; then
      fail "This job started with an older matrix command that cannot stop safely. Let it finish."
      return 1
    fi
    if [[ $running != "$action" || ( -n $target && $target != "$host" ) ]]; then
      fail "The job running on $CURRENT_HOST is matrix $running $host. To stop it, run matrix $running $host --stop."
      return 1
    fi

    # Both stop modes let Git finish changing the checkout. A concurrent
    # cleanup runs independently and never touches either lock.
    if [[ $running != clean ]]; then
      exec 6>>"$BUILD_DIR/checkout.lock"
      if ! flock -w 5 6; then
        fail "Git is changing the checkout on $CURRENT_HOST. Try again in a moment."
        return 1
      fi
      if [[ $option == --stop-force ]]; then
        echo "Warning! Interrupting installation can leave $host partly configured." >&2
      else
        exec 7>>"$BUILD_DIR/stop.lock"
        if ! flock -w 5 7 || phone_changing "$host" "$log"; then
          fail "matrix $running $host is already installing. Stopping now could leave it half done. To interrupt it anyway, run matrix $running $host --stop-force."
          return 1
        fi
      fi
    fi
    echo "Stopping matrix $running $host on $CURRENT_HOST."
    printf '%s\n' "$option" > "$log.stop"
    for _ in {1..12}; do
      if [[ $option == --stop ]] && phone_changing "$host" "$log"; then
        refused=1
        rm -f -- "$log.stop"
        break
      fi
      build_tmux send-keys -t matrix: C-c 2>/dev/null || true
      if timeout 5 tail --pid="$pid" -s 0.1 -f /dev/null; then break; fi
    done
    if [[ -n $refused ]]; then
      fail "matrix $running $host started installing before it could stop. Interrupting it with matrix $running $host --stop-force could leave it half done."
      return 1
    fi
    if [[ -s $log.status ]]; then read -r rc < "$log.status"; fi
    case "$rc" in
      130) echo "Stopped. Its locks are released and a new job can start." ;;
      0) echo "matrix $running $host finished before it could stop." ;;
      "")
        if kill -0 "$pid" 2>/dev/null; then
          fail "matrix $running $host is still finishing a step. It will stop after that. Check $log."
        else
          fail "matrix $running $host ended without a result. Check $log."
        fi
        return 1
        ;;
      *)
        fail "matrix $running $host failed before it could stop (exit $rc). Check $log."
        return 1
        ;;
    esac
  }

  follow_build() {
    local action="$1" host="$2" phone="$3" origin="$4" mode="$5"
    local log="" pid cleaning rc kind=build scope=all auto=""
    BUILD_DIR="$HOME/.local/state/matrix/builds"
    umask 077
    mkdir -p "$BUILD_DIR"

    # Serialize only the decision to start or join. The session belongs to
    # the worker, not to this lock or any of the log readers.
    exec 9>>"$BUILD_DIR/start.lock"
    flock 9
    use_worker main
    pid="$(build_pid)"
    if [[ $action == clean ]]; then
      if [[ $mode == --deep ]]; then scope=deep; fi
      if [[ $origin == local && ''${MATRIX_AUTO_CLEAN:-} == 1 ]]; then auto=1; fi
      if [[ -n $pid ]]; then read -r log < "$BUILD_CURRENT"; fi
      use_worker clean
      cleaning="$(build_pid)"
      if [[ $scope == deep && ( -n $pid || -n $cleaning ) ]]; then
        fail "Matrix is busy on $CURRENT_HOST. Run matrix clean --deep again after the job finishes."
        return 75
      fi
      if [[ -n $cleaning ]]; then
        # Never run two cleanups at once, even if the build just ended.
        pid="$cleaning"
      elif [[ -n $pid && $log != "$BUILD_DIR"/clean-* ]]; then
        # The timer asks every minute. Clean only once during each build.
        if [[ -z $auto || ! $BUILD_CURRENT -nt $BUILD_DIR/current ]]; then pid=""; fi
        scope=partial
      else
        use_worker main
      fi
    fi
    if [[ -n $pid ]]; then
      # Joining another job is not a full cleanup. Let the timer check the
      # disk again after it finishes.
      if [[ -n $auto ]]; then
        echo "Matrix is busy on $CURRENT_HOST. Deferring automatic cleanup."
        return 75
      fi
      read -r log < "$BUILD_CURRENT"
      echo "Matrix is already working on $CURRENT_HOST. Following the running job."
    else
      if [[ $action == clean ]]; then kind=clean; fi
      if [[ $action == security-update ]]; then kind=security; fi
      log="$BUILD_DIR/$kind-$(date -u +%Y%m%dT%H%M%S.%NZ)-$host.log"
      : > "$log"
      printf '%s\n' "$log" "$action" "$host" > "$BUILD_CURRENT"
      if [[ $scope == partial ]]; then
        echo "A build is running on $CURRENT_HOST. Only cleaning dangling Docker images and old build cache."
      fi

      build_tmux new-session -d -s matrix -c "$HOME" \
        "$BUILD_WORKER" "$action" "$host" "$phone" "$log" "$origin" "$scope" 9>&-
      pid="$(build_pid)"
    fi
    exec 9>&-
    echo "Following $log on $CURRENT_HOST. Ctrl+C stops watching."
    if [[ -n $pid ]]; then
      tail -n 80 --pid="$pid" -s 0.2 -f -- "$log" | show_log
    else
      # A very short job can finish before tmux answers.
      tail -n 80 -- "$log" | show_log
    fi
    if [[ ! -s $log.status ]] || ! read -r rc < "$log.status" || [[ ! $rc =~ ^[0-9]+$ ]]; then
      fail "The Matrix job on $CURRENT_HOST stopped without a result. Check $log."
      return 1
    fi
    # The timer should retry Nix and temporary files after the build.
    if [[ -n $auto && $scope == partial && $rc == 0 ]]; then return 75; fi
    return "$rc"
  }

  cmd_build() {
    # On the destination of an SSH request, host also equals CURRENT_HOST.
    # Keep the origin explicit so only a local deep clean empties home Trash.
    local origin="$1" action="$2" option="" mode="" preview="" arg
    local -a words=()
    shift
    for arg in "$@"; do
      case "$arg" in
        --stop | --stop-force | --log)
          if [[ -n $option && $option != "$arg" ]]; then
            fail "Use only one of --stop, --stop-force or --log."
            return 2
          fi
          option="$arg"
          ;;
        --deep | --openshell | --report)
          if [[ $action != clean || -n $mode ]]; then
            fail "Use only one of --deep, --openshell or --report with matrix clean."
            return 2
          fi
          mode="$arg"
          ;;
        --dry-run)
          if [[ $action != clean ]]; then fail "--dry-run requires matrix clean."; return 2; fi
          preview="$arg"
          ;;
        *) words+=("$arg") ;;
      esac
    done
    if [[ ( -n $option && -n $mode$preview ) || ( $mode == --report && -n $preview ) ]]; then
      fail "Use --report, --log, --stop or --stop-force on its own."
      return 2
    fi
    set -- "''${words[@]}"
    local host="''${2:-$CURRENT_HOST}" phone="" ip port user system adb rc=0
    if [[ $# -gt 3 || ! $host =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ || ( $action == clean && $# -gt 2 ) ]]; then
      fail "Invalid host or options. See matrix $action --help."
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
            # Only the explicit OpenShell review accepts terminal input.
            if [[ $mode == --openshell && -z $preview ]]; then
              ssh -t "''${SSH_OPTS[@]}" -p "$port" "$user@$ip" "matrix --on-host $host clean --openshell"
              return
            fi
            # The remote side has no terminal, so add the color here.
            ssh -nT "''${SSH_OPTS[@]}" -p "$port" "$user@$ip" \
              "matrix --on-host $host $action''${option:+ $option}''${mode:+ $mode}''${preview:+ $preview}" | show_log || rc=$?
            return "$rc"
          fi
          ;;
        android)
          if [[ $action != build || ( $# == 3 && ! $3 =~ ^adb(:[a-zA-Z0-9._:-]+)?$ ) ]]; then
            fail "Usage: matrix build $host [adb|adb:<serial>] [--stop | --stop-force | --log]"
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
      fail "Usage: matrix $action [host] [--stop | --stop-force | --log]"
      return 2
    fi
    if [[ -n $option ]]; then
      # A force stop addressed to a computer must never interrupt a phone
      # build running there. A remote request always names the computer.
      if [[ $host == "$CURRENT_HOST" && ( $option != --stop-force || ( $# == 1 && $origin == local ) ) ]]; then
        host=""
      fi
      if [[ $option == --log ]]; then last_log "$action" "$host"; else stop_build "$action" "$host" "$option"; fi
      return
    fi
    case "$mode" in
      --openshell) cmd_delegate "$SHELL_CLI" shell services.openshell --clean ''${preview:+"$preview"} ;;
      --report) "$BUILD_WORKER" clean-report "$origin" ;;
      *)
        if [[ -n $preview ]]; then
          "$BUILD_WORKER" "clean-preview''${mode:+-deep}" "$origin"
        else
          follow_build "$action" "$host" "$phone" "$origin" "$mode"
        fi
        ;;
    esac
  }
''
