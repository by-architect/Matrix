# common-script — what every `matrix` view shares (./default.nix puts it first).
#
# The host lists, running a snippet on one host (here or over SSH), and the
# small status cells the tables use. Returns the script text.
{ ... }:

''
  # --- hosts ------------------------------------------------------------------
  #
  # Two lists, both baked in by default.nix:
  #
  #   HOSTS_JSON    the NixOS hosts this flake builds: units, logs, fct state
  #   DEVICES_JSON  every device with a secrets entry, the phone included,
  #                 which only answers "can I reach it over SSH"

  # How every fan-out connects. BatchMode, because a password prompt in the
  # middle of a table helps nobody; accept-new, so a reinstalled host does not
  # need a manual ssh first.
  #
  # An ssh that sends nothing takes -n: the views call it inside
  # `while read …; done < <(list)`, and ssh reads its stdin, the rest of that
  # list, so every host after the first was silently left out (matrix
  # devices showed one phone, matrix services one host, check-android
  # checked one phone).
  SSH_OPTS=(-o ConnectTimeout=5 -o BatchMode=yes -o StrictHostKeyChecking=accept-new)

  # "<host>\t<ip>\t<port>\t<user>" for every entry of one of the lists.
  #
  # One jq call per list rather than four per host, which is what every view
  # used to spend before it had asked a single host anything.
  hosts_tsv() {
    jq -r '.[] | [.hostName, .ssh.ip, (.ssh.port | tostring), .userName] | @tsv' "$1" 2>/dev/null || true
  }

  # A device that is not a NixOS host (the phone) has no units and no fct
  # state to read — only an SSH port to knock on.
  is_nixos_host() {
    jq -e --arg h "$1" 'any(.[]; .hostName == $h)' "$HOSTS_JSON" >/dev/null 2>&1
  }

  # Run a snippet on one host: locally when it is this machine, over SSH
  # otherwise. Same shape every fan-out view needs, so they do not each
  # reimplement the local-vs-remote branch.
  #
  # The snippet must not contain a single quote: over SSH it travels as
  # `bash -c '<snippet>'`, and one apostrophe ends that quoting early. The
  # remote side then runs nothing and the host just looks empty.
  run_on_host() {
    local host="$1" ip="$2" port="$3" user="$4" script="$5"
    if [ "$host" = "$CURRENT_HOST" ]; then
      bash -c "$script" 2>/dev/null
    else
      ssh -n "''${SSH_OPTS[@]}" -p "$port" "$user@$ip" "bash -c '$script'" 2>/dev/null
    fi
  }

  # A bare, fast SSH probe — no remote command needed, just whether an
  # authenticated connection can be established at all. Distinguishes
  # "connected" (auth succeeded) from "unreachable" (timeout/refused) from
  # "auth failed" (host is up, but our key doesn't work there).
  #
  # The answer is matched with a here-string rather than `echo "$out" | grep
  # -q`: under pipefail, grep -q leaving early can kill the echo with SIGPIPE,
  # and the whole test then reads as "no match".
  probe_device() {
    local ip="$1" port="$2" user="$3"
    local out status
    out="$(ssh -n -o ConnectTimeout=3 -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
      -p "$port" "$user@$ip" true 2>&1)"
    status=$?
    if [ "$status" -eq 0 ]; then
      echo "connected"
    elif grep -qi "permission denied\|authentication" <<< "$out"; then
      echo "auth failed"
    elif grep -qi "connection refused" <<< "$out"; then
      echo "refused"
    elif grep -qi "no route to host\|host is unreachable\|network is unreachable" <<< "$out"; then
      echo "unreachable"
    elif grep -qi "timed out\|timeout" <<< "$out"; then
      echo "timeout"
    else
      echo "unreachable"
    fi
  }

  # --- cells ------------------------------------------------------------------

  # A unit's state as one colored cell: ● active, ○ failed, ◐ anything else.
  status_cell() {
    local state="$1" label="$2"
    case "$state" in
      active) cell success "● $label" ;;
      failed) cell error "○ $label" ;;
      activating|reloading|deactivating) cell warning "◐ $label" ;;
      *) cell muted "◐ $label" ;;
    esac
  }

  device_status_cell() {
    case "$1" in
      connected) cell success "● $1" ;;
      "auth failed"|refused) cell error "○ $1" ;;
      timeout) cell warning "◐ $1" ;;
      *) cell muted "◐ $1" ;;
    esac
  }

  # A number of seconds as something a person reads at a glance: 45s, 4m 10s,
  # 2h 5m, 3d 4h. Two units at most — the third is never the interesting one.
  human_duration() {
    local s="''${1:-0}"
    if [ -z "$s" ] || [ -n "''${s//[0-9]/}" ]; then printf '?'; return 0; fi
    if [ "$s" -lt 60 ]; then printf '%ds' "$s"
    elif [ "$s" -lt 3600 ]; then printf '%dm %ds' $((s / 60)) $((s % 60))
    elif [ "$s" -lt 86400 ]; then printf '%dh %dm' $((s / 3600)) $((s % 3600 / 60))
    else printf '%dd %dh' $((s / 86400)) $((s % 86400 / 3600))
    fi
  }
''
