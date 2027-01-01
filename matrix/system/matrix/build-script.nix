# The caller only starts the worker and follows its file. A remote host
# does both locally so losing SSH has the same effect as stopping tail.
{ ... }:
''
  # All jobs, including cleanup, share the same worker and start lock.
  use_worker() {
    BUILD_SOCKET="$BUILD_DIR/worker.sock" BUILD_CURRENT="$BUILD_DIR/current"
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
    local action="$1" target="$2" kind=build i log first running=""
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
      use_worker
      if [[ -n $(build_pid) ]]; then read -r running < "$BUILD_CURRENT" || true; fi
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
    local log="" running="" host="" pid="" rc="" refused=""
    BUILD_DIR="$HOME/.local/state/matrix/builds"
    umask 077
    mkdir -p "$BUILD_DIR"

    # Keep new jobs waiting until this one is gone.
    exec 9>>"$BUILD_DIR/start.lock"
    flock 9
    use_worker
    pid="$(build_pid)"
    if [[ -z $pid ]]; then
      echo "Nothing to stop. No Matrix job is running on $CURRENT_HOST."
      return 0
    fi
    { read -r log; read -r running; read -r host; } < "$BUILD_CURRENT" || true
    if [[ -z $running || -z $host ]]; then
      fail "This job started with an older matrix command that cannot stop safely. Let it finish."
      return 1
    fi
    # Any action can stop the shared worker. Only a forced stop needs the
    # original action, since it can interrupt installation.
    if [[ ( -n $target && $target != "$host" ) || ( $option == --stop-force && $running != "$action" ) ]]; then
      fail "The job running on $CURRENT_HOST is matrix $running $host."
      return 1
    fi

    # Both stop modes let Git finish changing the checkout.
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
    printf '%s %s\n' "$action" "$option" > "$log.stop"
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

  # The start lock serializes changes with timer ticks. Keep the timer
  # armed so expiry also works after a reboot or a missed check.
  security_schedule() {
    local request="$1" file="$BUILD_DIR/security-paused-until" now expires=0 hours
    now=$(date +%s)
    case "$request" in
      --pause=*)
        hours="''${request#--pause=}"
        expires=$((now + hours * 3600))
        printf '%s\n' "$expires" > "$file.tmp"
        mv -f -- "$file.tmp" "$file"
        ;;
      --resume)
        rm -f -- "$file"
        echo "Pause cleared on $CURRENT_HOST. The next scheduled check can run."
        return 0
        ;;
      *)
        if [[ -f $file ]]; then
          if ! read -r expires < "$file" || [[ ! $expires =~ ^[1-9][0-9]{0,13}$ ]]; then
            fail "Invalid security update pause on $CURRENT_HOST. Clear it with matrix security-update --resume."
            return 1
          fi
          if (( expires <= now )); then rm -f -- "$file"; fi
        fi
        ;;
    esac
    if (( expires > now )); then
      echo "Automatic security updates on $CURRENT_HOST paused until $(date -d "@$expires" '+%F %T %Z')."
      if [[ -z $request ]]; then return 75; fi
    elif [[ $request == --status ]]; then
      echo "Automatic security updates on $CURRENT_HOST are not paused."
    fi
  }

  follow_build() {
    local action="$1" host="$2" phone="$3" origin="$4" mode="$5"
    local log="" pid rc kind=build running=""
    BUILD_DIR="$HOME/.local/state/matrix/builds"
    umask 077
    mkdir -p "$BUILD_DIR"

    # Serialize only the decision to start or join. The session belongs to
    # the worker, not to this lock or any of the log readers.
    exec 9>>"$BUILD_DIR/start.lock"
    flock 9
    if [[ $action == security-update ]]; then
      if [[ -n $mode ]]; then
        security_schedule "$mode"
        return
      elif [[ $origin == local && ''${MATRIX_AUTO_SECURITY:-} == 1 ]]; then
        origin=automatic
        security_schedule "" || return $?
      fi
    fi
    use_worker
    pid="$(build_pid)"
    if [[ $action == clean && $origin == local && ''${MATRIX_AUTO_CLEAN:-} == 1 ]]; then
      origin=automatic
      mode=""
    fi
    if [[ -n $pid ]]; then
      { read -r log; read -r running; } < "$BUILD_CURRENT" || true
      # Never count the result of a build as a successful cleanup. Exit 75
      # leaves the timer armed for its next disk check, even on build failure.
      if [[ $action == clean && ( $running != clean || $origin == automatic || $mode == --deep ) ]]; then
        echo "Deferring cleanup on $CURRENT_HOST while matrix ''${running:-job} is running."
        return 75
      fi
      echo "Matrix is already working on $CURRENT_HOST. Following the running job."
    else
      if [[ $action == clean ]]; then kind=clean; fi
      if [[ $action == security-update ]]; then kind=security; fi
      log="$BUILD_DIR/$kind-$(date -u +%Y%m%dT%H%M%S.%NZ)-$host.log"
      : > "$log"
      printf '%s\n' "$log" "$action" "$host" > "$BUILD_CURRENT"
      build_tmux new-session -d -s matrix -c "$HOME" \
        "$BUILD_WORKER" "$action" "$host" "$phone" "$log" "$origin" "$mode" 9>&-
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
    return "$rc"
  }

  cmd_build() {
    # On the destination of an SSH request, host also equals CURRENT_HOST.
    # Keep the origin explicit so only a local deep clean empties home Trash.
    local origin="$1" action="$2" option="" mode="" preview="" arg hours
    local -a words=()
    shift
    while (( $# )); do
      arg="$1"
      shift
      case "$arg" in
        --pause | --pause=* | --resume | --status)
          if [[ $action != security-update || -n $mode ]]; then
            fail "Use --pause [hours], --resume or --status with matrix security-update."
            return 2
          fi
          mode="$arg"
          if [[ $arg == --pause* ]]; then
            hours="''${arg#--pause=}"
            if [[ $arg == --pause ]]; then
              hours=1
              if [[ ''${1:-} =~ ^[0-9] ]]; then hours="$1"; shift; fi
            fi
            if [[ ! $hours =~ ^([1-9][0-9]{0,9})h?$ ]]; then
              fail "Specify a positive whole number of hours for --pause."
              return 2
            fi
            mode="--pause=''${BASH_REMATCH[1]}"
          fi
          ;;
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
      fail "Use a single action. See matrix $action --help."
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
          if [[ ( $action != build && $option != --stop ) || ( $# == 3 && ! $3 =~ ^adb(:[a-zA-Z0-9._:-]+)?$ ) ]]; then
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
