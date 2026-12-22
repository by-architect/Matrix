# ssh-link-script — the shell behind `ssh-link` (./default.nix).
#
# ./default.nix bakes in HOSTS_FILE and the settings; this is the rest.
# Returns the script text.
{ ... }:

''
  STATE_DIR=/run/matrix-ssh

  log() {
    log_output --journal --tag matrix-ssh-link --service ssh-link \
      --command "$1" --status "$2" --name "$3" --log "$4"
  }

  # The socket the user's own ssh looks for: ControlPath in
  # matrix/home/ssh is ~/.ssh/cm-%r@%h:%p, and every caller in
  # this repo connects as user@ip -p port, so this is the one they all share.
  socket_for() { printf '%s/.ssh/cm-%s@%s:%s' "$LOCAL_HOME" "$1" "$2" "$3"; }

  # Does an SSH server answer at ip:port? Only a TCP connect plus the
  # 4-byte banner, under a hard 5-second limit (a sleeping phone takes
  # ~2.5), so a machine that is off costs 5 seconds and nothing else.
  probe() {
    local banner
    # shellcheck disable=SC2016  # $1/$2 belong to the inner bash
    banner="$(timeout -s KILL 5 bash -c 'exec 3<>"/dev/tcp/$1/$2" && head -c 4 <&3' _ "$1" "$2" 2>/dev/null)" || return 1
    [ "$banner" = "SSH-" ]
  }

  master_alive() {
    [ -S "$1" ] && timeout -s KILL 3 runuser -u "$LOCAL_USER" -- ssh -S "$1" -O check _ >/dev/null 2>&1
  }

  # One shared, kept-open connection to the machine. Every ssh, rsync, git
  # and sm call to it rides on this instead of logging in again, and its
  # keepalives are how a dead link is noticed (ALIVE_INTERVAL x 2 seconds).
  # -f returns once logged in; timeout only covers the login itself.
  master_start() {
    local user="$1" ip="$2" port="$3" sock
    sock="$(socket_for "$user" "$ip" "$port")"
    rm -f "$sock"
    timeout -s KILL 20 runuser -u "$LOCAL_USER" -- ssh -fNM -S "$sock" \
      -o ControlPersist=yes -o BatchMode=yes -o ConnectTimeout=5 \
      -o StrictHostKeyChecking=accept-new \
      -o ServerAliveInterval="$ALIVE_INTERVAL" -o ServerAliveCountMax=2 \
      -p "$port" "$user@$ip" >/dev/null 2>&1
  }

  master_stop() {
    local sock="$1"
    [ -e "$sock" ] || return 0
    timeout -s KILL 3 runuser -u "$LOCAL_USER" -- ssh -S "$sock" -O exit _ >/dev/null 2>&1 || true
    rm -f "$sock"
  }

  # The sshfs mount at a path, read from mountinfo rather than with
  # mountpoint/stat: those touch the mount, and a dead one hangs them.
  # Prints the FUSE connection number (the minor of the device id).
  sshfs_conn() {
    awk -v p="$1" '$5 == p && $0 ~ / - fuse\.sshfs / { split($3, d, ":"); print d[2]; exit }' /proc/self/mountinfo
  }

  # Let go of a mount without waiting for it. Aborting the FUSE connection
  # makes every call stuck on it (a frozen `cd`, an `ls` in another shell)
  # fail at once instead of hanging; the lazy unmount then detaches it.
  release_mount() {
    local path="$1" conn
    conn="$(sshfs_conn "$path")"
    [ -n "$conn" ] || return 0
    if [ -w "/sys/fs/fuse/connections/$conn/abort" ]; then
      echo 1 > "/sys/fs/fuse/connections/$conn/abort" || true
    fi
    umount -l "$path" 2>/dev/null || true
  }

  # A mount that answers nothing in 3 seconds is dead, whatever the probe says.
  mount_stale() {
    local path="$1"
    [ -n "$(sshfs_conn "$path")" ] || return 1
    ! timeout -s KILL 3 stat -f "$path" >/dev/null 2>&1
  }

  automount_unit() { systemd-escape -p --suffix=automount "$1"; }

  write_state() {
    local name="$1" state="$2" since="$3" ip="$4" port="$5" mount="$6"
    jq -n --arg host "$name" --arg state "$state" --argjson since "$since" \
      --arg ip "$ip" --argjson port "$port" --arg mount "$mount" \
      '{host: $host, state: $state, since: $since, ip: $ip, port: $port, mount: $mount}' \
      > "$STATE_DIR/$name.tmp"
    mv -f "$STATE_DIR/$name.tmp" "$STATE_DIR/$name"
  }

  go_down() {
    local name="$1" user="$2" ip="$3" port="$4" mount="$5"
    if [ -n "$mount" ]; then
      systemctl stop "$(automount_unit "$mount")" 2>/dev/null || true
      release_mount "$mount"
      systemctl reset-failed "$(systemd-escape -p --suffix=mount "$mount")" 2>/dev/null || true
    fi
    if [ "$KEEP" = 1 ]; then master_stop "$(socket_for "$user" "$ip" "$port")"; fi
  }

  ensure_up() {
    local mount="$1" unit
    [ -n "$mount" ] || return 0
    unit="$(automount_unit "$mount")"
    systemctl is-active -q "$unit" || systemctl start "$unit" 2>/dev/null || true
  }

  cmd_watch() {
    mkdir -p "$STATE_DIR"
    declare -A STATE FAILS SINCE
    local count i name user ip port mount alive now
    count="$(jq 'length' "$HOSTS_FILE")"
    log watch started "-" "watching $count machine(s) every ''${INTERVAL}s"

    while true; do
      for i in $(seq 0 $((count - 1))); do
        name="$(jq -r ".[$i].name" "$HOSTS_FILE")"
        user="$(jq -r ".[$i].user" "$HOSTS_FILE")"
        ip="$(jq -r ".[$i].ip" "$HOSTS_FILE")"
        port="$(jq -r ".[$i].port" "$HOSTS_FILE")"
        mount="$(jq -r ".[$i].mount" "$HOSTS_FILE")"

        alive=0
        if [ "$KEEP" = 1 ]; then
          # While the shared connection lives, its keepalives are the check:
          # no new login, nothing in the other machine's logs every few
          # seconds. Only without one is the port probed (and a new one made).
          if master_alive "$(socket_for "$user" "$ip" "$port")"; then
            alive=1
          elif probe "$ip" "$port" && master_start "$user" "$ip" "$port"; then
            alive=1
          fi
        elif probe "$ip" "$port"; then
          alive=1
        fi
        if [ "$alive" = 1 ] && [ -n "$mount" ] && mount_stale "$mount"; then
          log mount warning "$name" "$mount stopped answering; letting it go"
          release_mount "$mount"
        fi

        now="$(date +%s)"
        if [ "$alive" = 1 ]; then
          FAILS[$name]=0
          if [ "''${STATE[$name]:-}" != up ]; then
            STATE[$name]=up; SINCE[$name]="$now"
            log link success "$name" "reachable at $ip:$port"
          fi
          ensure_up "$mount"
        else
          FAILS[$name]=$(( ''${FAILS[$name]:-0} + 1 ))
          # Down only after DOWN_AFTER misses in a row, so one lost packet
          # does not tear a working mount away.
          if [ "''${STATE[$name]:-}" != down ] && [ "''${FAILS[$name]}" -ge "$DOWN_AFTER" ]; then
            if [ -n "''${STATE[$name]:-}" ]; then log link fail "$name" "unreachable at $ip:$port; mount and connection released"; fi
            STATE[$name]=down; SINCE[$name]="$now"
            go_down "$name" "$user" "$ip" "$port" "$mount"
          fi
        fi
        if [ -n "''${STATE[$name]:-}" ]; then
          write_state "$name" "''${STATE[$name]}" "''${SINCE[$name]}" "$ip" "$port" "$mount"
        fi
      done
      sleep "$INTERVAL"
    done
  }

  cmd_status() {
    local f host state since mount
    table_begin "SSH links"
    table_columns MACHINE STATE SINCE MOUNT
    table_empty "no state yet (is matrix-ssh-link running?)"
    for f in "$STATE_DIR"/*; do
      [ -f "$f" ] || continue
      case "$f" in *.tmp) continue ;; esac
      host="$(jq -r .host "$f")"; state="$(jq -r .state "$f")"
      since="$(date -d "@$(jq -r .since "$f")" '+%d.%m %H:%M:%S')"
      mount="$(jq -r .mount "$f")"
      if [ "$state" = up ]; then state="$(cell success "● up")"; else state="$(cell error "○ down")"; fi
      table_row "$host" "$state" "$since" "''${mount:--}"
    done
    table_end
  }

  # -h answers after a command too (`ssh-link status -h`), instead of the
  # command running with an argument it ignores.
  if help_wanted "$@"; then help_output "$@"; exit 0; fi

  case "''${1:-}" in
    watch) cmd_watch ;;
    status) cmd_status ;;
    help) shift; help_output "$@" ;;
    --json) help_output --json ;;
    "") help_output ;;
    *) fail "unknown command: $1"; help_output >&2; exit 1 ;;
  esac
''
