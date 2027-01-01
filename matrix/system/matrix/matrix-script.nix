# matrix-script — the `matrix` command itself (./default.nix puts it last).
#
# The fleet views (services, devices), the hand-off to the commands
# matrix fronts (sync, shell, security, vpn, tor, config, vault, theme, miracast), the live screen (monitor), and the
# dispatcher (`matrix voice` is voice-script.nix). The other views
# live in common-, log-, status- and health-script.nix, which default.nix
# puts in front of this. Returns the script text.
{ ... }:

''
  # --- services ---------------------------------------------------------------

  # Query one host over SSH: system units (matrix-*, and the docker-matrix-*
  # containers) plus that host's own user units. Emits "NAME<TAB>ACTIVE<TAB>SUB"
  # lines, system first then user.
  query_host() {
    local ip="$1" port="$2" user="$3"
    ssh -n "''${SSH_OPTS[@]}" -p "$port" "$user@$ip" '
        systemctl list-units "matrix-*" "docker-matrix-*" --all --no-legend --plain 2>/dev/null | awk "{print \$1\"\t\"\$3\"\t\"\$4}"
        systemctl --user list-units "matrix-*" --all --no-legend --plain 2>/dev/null | awk "{print \$1\"\t\"\$3\"\t\"\$4}"
      ' 2>/dev/null
  }

  cmd_services() {
    local host ip port user name active sub
    while IFS=$'\t' read -r host ip port user; do
      table_begin "$host"
      table_empty "unreachable or no matrix services"
      while IFS=$'\t' read -r name active sub; do
        [ -n "$name" ] || continue
        table_row "$name" "$(status_cell "$active" "$active ($sub)")"
      done < <(query_host "$ip" "$port" "$user")
      table_end
      echo
    done < <(hosts_tsv "$HOSTS_JSON")
  }

  # --- devices ----------------------------------------------------------------

  cmd_devices() {
    local host ip port user status
    table_begin "Devices"
    table_empty "no devices declared"
    while IFS=$'\t' read -r host ip port user; do
      status="$(probe_device "$ip" "$port" "$user")"
      table_row "$host" "$(device_status_cell "$status")"
    done < <(hosts_tsv "$DEVICES_JSON")
    table_end
  }

  # --- monitor ----------------------------------------------------------------
  #
  # The live screen, ./monitor. It gets what every view here uses — the host
  # lists, the log paths, this host's name — in the environment, plus this
  # command's own path, which its agent runs for `health`, `security shield`
  # and `sync` (the screen never re-implements a check). `exec`, so the
  # terminal and Ctrl+C belong to it.
  cmd_monitor() {
    if [ -z "$MONITOR_BIN" ]; then
      fail "matrix monitor is not built on $CURRENT_HOST (services.matrix.monitor.enable)"
      return 1
    fi
    MATRIX_HOSTS_JSON="$HOSTS_JSON" \
      MATRIX_DEVICES_JSON="$DEVICES_JSON" \
      MATRIX_LOG_PATHS_JSON="$LOG_PATHS_JSON" \
      MATRIX_CURRENT_HOST="$CURRENT_HOST" \
      MATRIX_SELF="$0" \
      MATRIX_ANDROID_APPS="$MONITOR_APPS" \
      exec "$MONITOR_BIN" "$@"
  }

  # --- the commands matrix fronts ----------------------------------------------

  # Hand the rest of the line to a service's own CLI.
  #
  # Delegation rather than reimplementation: that binary is where the command
  # actually lives, with the runtimeInputs (borg, rsync, arp-scan) and the
  # baked registries its module generated. Copying those into matrix would mean
  # two definitions of every command and matrix carrying every dependency of
  # every service it fronts.
  #
  # `exec` so signals, exit status and Ctrl+C reach the real command directly —
  # `matrix sync backup foo` has to be interruptible exactly as the underlying
  # runner is, and an intermediate shell would swallow that.
  cmd_delegate() {
    local cli="$1" group="$2" option="$3"; shift 3
    if [ -z "$cli" ]; then
      fail "matrix $group: $option is not enabled on $CURRENT_HOST"
      return 1
    fi
    exec "$cli" "$@"
  }

  delegate_group() {
    local group="$1"; shift
    case "$group" in
      sync) cmd_delegate "$SYNC_CLI" sync services.sync-backup-manager "$@" ;;
      shell | shells) cmd_delegate "$SHELL_CLI" "$group" services.openshell "$@" ;;
      security) cmd_delegate "$SECURITY_CLI" security services.security-manager "$@" ;;
      # The VPN lives at `matrix security shield vpn` now, next to the rest of
      # what says how exposed this machine is. `matrix vpn` stays because the
      # desktop's buttons and muscle memory both still say it.
      vpn) cmd_delegate "$VPN_CLI" vpn programs.matrix-vpn "$@" ;;
      # Tor, at `matrix security shield tor` too (matrix/system/tor).
      tor) cmd_delegate "$TOR_CLI" tor programs.matrix-tor "$@" ;;
      # The vault the builds read, and new keys made into it (matrix/system/nx-vault).
      config) cmd_delegate "$CONFIG_CLI" config programs.nx-vault "$@" ;;
      vault) cmd_delegate "$VAULT_CLI" vault programs.nx-vault "$@" ;;
      theme) exec "$THEME_CLI" "$@" ;;
      # Miracast: this screen on a TV, a phone's here (modules/system/apps/miracast).
      miracast) cmd_delegate "$MIRACAST_CLI" miracast programs.miracast "$@" ;;
    esac
  }

  # `matrix help <words>` and `matrix -h <words>`: a command matrix fronts
  # answers for itself, from its own declared help; everything else is a
  # screen of this one.
  matrix_help() {
    local arg i=0
    for arg in "$@"; do
      i=$((i + 1))
      case "$arg" in
        -*) continue ;;
        sync | shell | shells | security | vpn | tor | config | vault | theme | miracast)
          shift "$i"
          delegate_group "$arg" "$@" --help
          return $?
          ;;
        # The old name answers with the screen of the new one.
        check-health)
          shift "$i"
          help_output health "$@"
          return $?
          ;;
      esac
      break
    done
    help_output "$@"
  }

  # Every command and subcommand answers -h. The commands matrix fronts get
  # the whole line first, so `matrix sync restore -h` is theirs to answer.
  case "''${1:-}" in
    sync | shell | shells | security | vpn | tor | config | vault | theme | miracast)
      group="$1"
      shift
      delegate_group "$group" "$@"
      exit $?
      ;;
    help)
      shift
      matrix_help "$@"
      exit $?
      ;;
  esac

  if help_wanted "$@"; then
    matrix_help "$@"
    exit $?
  fi

  case "''${1:-}" in
    build | clean | update | security-update) cmd_build local "$@" ;;
    --on-host)
      # Check the destination before touching the checkout. Never forward
      # the command again if an address points at the wrong machine.
      if [[ $# -lt 3 || $# -gt 5 || $2 != "$CURRENT_HOST" || ! $3 =~ ^(build|clean|update|security-update)$ ||
        ( $# -ge 4 && ! $4 =~ ^--(stop|stop-force|log|deep|openshell|report|dry-run)$ &&
          ! ( $3 == security-update && $4 =~ ^--(pause=[1-9][0-9]{0,9}|resume|status)$ ) ) ||
        ( $# == 5 && ( $5 != --dry-run || ! $4 =~ ^--(deep|openshell)$ ) ) ]]; then
        fail "Invalid Matrix request for $CURRENT_HOST."
        exit 2
      fi
      cmd_build remote "''${@:3}"
      ;;
    connections) shift; exec "$CONNECTIONS_PYTHON" -I "$CONNECTIONS_SCRIPT" "$@" ;;
    monitor) shift; cmd_monitor "$@" ;;
    services) cmd_services ;;
    devices) cmd_devices ;;
    status) shift; cmd_status "$@" ;;
    health) shift; cmd_health "$@" ;;
    # The old name of the sweep. It ran every check, so on its own it still
    # does; `matrix health` with nothing is the list of checks now.
    check-health)
      shift
      if [ "$#" -eq 0 ]; then cmd_health check-all; else cmd_health "$@"; fi
      ;;
    log) shift; cmd_log "$@" ;;
    voice) shift; cmd_voice "$@" ;;
    --json) help_output --json ;;
    "")
      help_output
      exit 1
      ;;
    *)
      fail "unknown command: $1"
      echo >&2
      help_output >&2
      exit 1
      ;;
  esac
''
