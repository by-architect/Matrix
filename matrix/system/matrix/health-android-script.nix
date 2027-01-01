# health-android-script — `matrix health check-android`: every Android phone in
# the inventory (matrix.machine.system = "android"), checked from this machine (./default.nix
# puts it after health-script.nix, whose table and rows it fills).
#
# How it works:
#   1. A phone runs no matrix of its own, so this machine checks it over the
#      tailnet: Tailscale's view of it (online, key expiry, a Tailscale ping),
#      then its SSH.
#   2. Over that SSH it sends health-android-probe.sh, which collects on the
#      phone: as the SSH user (an app's uid) and once as root (Nixup's state,
#      Android's). The probe only reports; every judgement is made here, from
#      the sections it prints.
#   3. From here again: the ports the phone's Nixup units listen on (MPD, …)
#      and adb, tried over the tailnet, the way the PCs use them.
#   4. Rows go in check-android's part of the table, as "<phone>/<area>":
#      tailnet, ssh, nixup, unit, tailscale, network, device, apps, settings.
# Returns the script text.
{ ... }:

''
  # ---------------------------------------------------------------------------
  # check-android
  #
  # A phone that is away (no Wi-Fi, no data, switched off) is the normal state
  # of a phone, not a failure: it is one warning, and its other checks are
  # skipped rather than each failing on a timeout. A phone that answers but
  # will not let this machine in, or whose services are down, fails.
  #
  # Drift — an app of the config missing, a setting changed by hand — is a
  # warning: the phone works, and the next matrix build <phone> puts it back.
  # ---------------------------------------------------------------------------

  # The phone being checked, its address, and the folder its probe's
  # sections are kept in.
  ANDROID_HOST=""
  ANDROID_IP=""
  ANDROID_DIR=""
  # What it may reach (matrix.machine.access in its host file: all, none or names), and the machines it may
  # reach as a JSON list of names.
  ANDROID_GROUP=""
  ANDROID_REACHES="[]"
  # yes, no or unknown: whether Tailscale here sees the phone online.
  HEALTH_ANDROID_ONLINE=unknown

  # One row of this phone's: health_row with "<phone>/<area>" as its service.
  arow() { health_row "$1" "$ANDROID_HOST/$2" "$3" "''${4:-}"; }

  # A section the probe printed, or nothing; asec1 its first line. Read
  # whole, not cut short by head: under pipefail a reader that leaves early
  # can fail the line that feeds it.
  asec() { cat "$ANDROID_DIR/$1" 2>/dev/null || true; }
  asec1() { sed -n 1p "$ANDROID_DIR/$1" 2>/dev/null || true; }

  # Whether a value is a whole number, before it goes into $(( )): under
  # set -u a word there is read as an unset variable, and ends the check.
  is_int() { [[ "''${1:-}" =~ ^-?[0-9]+$ ]]; }

  # Days from now until a date, negative once past.
  days_until() {
    local ts now
    now="$(date +%s)"
    ts="$(date -d "$1" +%s 2>/dev/null || echo "$now")"
    printf '%s' $(( (ts - now) / 86400 ))
  }

  health_android() {
    local scratch="$1" host ip port user group reaches found=0
    while IFS=$'\t' read -r host ip port user group reaches; do
      [ -n "$host" ] || continue
      found=1
      ANDROID_HOST="$host"
      ANDROID_IP="$ip"
      ANDROID_DIR="$scratch/android-$host"
      ANDROID_GROUP="$group"
      ANDROID_REACHES="$reaches"
      mkdir -p "$ANDROID_DIR"
      health_android_device "$ip" "$port" "$user"
    done < <(jq -r '.[] | select(.system == "android")
      | [.hostName, .ssh.ip, (.ssh.port | tostring), .userName,
         (if .access == "all" then "all" elif ((.access // []) | length) == 0 then "none" else (.access | join(", ")) end),
         ((.reaches // []) | tojson)]
      | @tsv' "$DEVICES_JSON" 2>/dev/null || true)

    [ "$found" = 1 ] || health_row skip android "phones" "no host file says matrix.machine.system = \"android\""
    return 0
  }

  health_android_device() {
    local ip="$1" port="$2" user="$3" ssh_status

    # Tailscale's view first: it says "away" in a second, where SSH would
    # take its whole timeout to say the same. Called directly, not in $(…):
    # its rows go into this table, and a subshell would lose them.
    health_android_tailnet "$ip"

    ssh_status="$(probe_device "$ip" "$port" "$user")"
    case "$ssh_status" in
      connected)
        arow pass ssh "login" "$user@$ip:$port"
        ;;
      "auth failed")
        arow fail ssh "login" "answers, but does not let $(id -un)@$CURRENT_HOST in — this machine's key?"
        ;;
      refused)
        arow fail ssh "login" "nothing listens on port $port — Nixup's sshd is not running"
        ;;
      *)
        if [ "$HEALTH_ANDROID_ONLINE" = no ]; then
          arow warn ssh "login" "the phone is away (offline on the tailnet)"
        else
          arow fail ssh "login" "$ssh_status on $ip:$port"
        fi
        ;;
    esac

    if [ "$ssh_status" != connected ]; then
      arow skip phone "everything on the phone" "needs ssh"
      return 0
    fi

    health_android_probe "$ip" "$port" "$user" || return 0
    health_android_clock
    health_android_nixup
    health_android_units
    health_android_tailscale
    health_android_network "$ip"
    health_android_ports "$ip"
    health_android_device_state
    health_android_apps
    health_android_settings
  }

  # ---------------------------------------------------------------------------
  # From here: Tailscale's view of the phone.
  # ---------------------------------------------------------------------------
  health_android_tailnet() {
    local ip="$1" ts peer online seen expiry left pong
    HEALTH_ANDROID_ONLINE=unknown

    if ! command -v tailscale >/dev/null 2>&1; then
      arow skip tailnet "online" "tailscale is not installed on $CURRENT_HOST"
      return 0
    fi
    ts="$(tailscale status --json 2>/dev/null || true)"
    if [ -z "$ts" ]; then
      arow skip tailnet "online" "tailscale on $CURRENT_HOST is not answering"
      return 0
    fi
    # Kept for the probe: the PCs the phone is asked to reach are the ones
    # Tailscale here sees online.
    printf '%s' "$ts" > "$ANDROID_DIR/tailscale-here"

    peer="$(jq -c --arg ip "$ip" \
      'first((.Peer // {})[] | select((.TailscaleIPs // []) | index($ip))) // empty' <<< "$ts" 2>/dev/null || true)"
    if [ -z "$peer" ]; then
      # The address in its vault note is the one every PC uses for the phone
      # (rmpc, the music mirror, ssh): no peer with it fails even when the
      # phone itself is fine.
      arow fail tailnet "online" "no peer has $ip — the phone left the tailnet, or its address changed"
      HEALTH_ANDROID_ONLINE=no
      return 0
    fi

    online="$(jq -r '.Online // false' <<< "$peer")"
    if [ "$online" = true ]; then
      arow pass tailnet "online" "$ip"
    else
      seen="$(jq -r '.LastSeen // empty' <<< "$peer")"
      arow warn tailnet "online" "offline''${seen:+, last seen $(relative_time "$seen")}"
    fi

    # The phone's node key: when it expires the phone drops off the tailnet,
    # and MPD, the music mirror and this check with it. Same thresholds as
    # check-secrets.
    expiry="$(jq -r '.KeyExpiry // empty' <<< "$peer")"
    if [ "$(jq -r '.Expired // false' <<< "$peer")" = true ]; then
      arow fail tailnet "key expiry" "EXPIRED — log the phone in to Tailscale again"
    elif [ -z "$expiry" ]; then
      arow pass tailnet "key expiry" "expiry disabled for this node"
    else
      left="$(days_until "$expiry")"
      if [ "$left" -lt 14 ]; then
        arow fail tailnet "key expiry" "$left days left — renew before it drops off"
      elif [ "$left" -lt 30 ]; then
        arow warn tailnet "key expiry" "$left days left"
      else
        arow pass tailnet "key expiry" "$left days left"
      fi
    fi

    if [ "$online" != true ]; then
      HEALTH_ANDROID_ONLINE=no
      return 0
    fi
    HEALTH_ANDROID_ONLINE=yes

    # One ping through Tailscale itself, not ICMP: whether the two reach each
    # other straight or through a relay (DERP), and how fast. A relay works,
    # only slower — after the phone moves from mobile data to Wi-Fi Tailscale
    # stays on one for a minute or two.
    pong="$(tailscale ping --c 1 --until-direct=false --timeout 5s "$ip" 2>&1 || true)"
    case "$pong" in
      *"pong from"*" via DERP("*)
        arow pass tailnet "tailscale ping" \
          "through relay $(sed -n 's/.* via DERP(\([^)]*\)).* in \([0-9.]*m\{0,1\}s\).*/\1, \2/p' <<< "$pong" | head -n 1)"
        ;;
      *"pong from"*)
        arow pass tailnet "tailscale ping" \
          "direct, $(sed -n 's/.* in \([0-9.]*m\{0,1\}s\).*/\1/p' <<< "$pong" | head -n 1)"
        ;;
      *[Aa]ccess\ denied* | *permission*)
        arow skip tailnet "tailscale ping" "$(id -un) may not ping through tailscale here"
        ;;
      *)
        arow fail tailnet "tailscale ping" "no answer in 5s: $(tail -n 1 <<< "$pong")"
        ;;
    esac
  }

  # ---------------------------------------------------------------------------
  # The probe: health-android-probe.sh, sent over SSH and split into sections.
  # ---------------------------------------------------------------------------

  # "<name> <address> <tailnet name> <ssh port>" for each NixOS host the phone
  # should reach: this machine, and every other one Tailscale here sees
  # online (one that is off says nothing about the phone).
  # Only the ones the phone may reach (its access): a test phone's
  # group reaches none of them, so it is asked to reach none.
  health_android_peers() {
    local here="$ANDROID_DIR/tailscale-here"
    [ -s "$here" ] || printf 'null' > "$here"
    jq -r --arg self "$CURRENT_HOST" --argjson reaches "$ANDROID_REACHES" --slurpfile ts "$here" '
      ($ts[0] // {}) as $t
      | [($t.Peer // {})[] | select(.Online // false) | (.TailscaleIPs // [])[]] as $online
      | .[]
      | select(.hostName as $name | $reaches | index($name))
      | select(.hostName == $self or $t == {} or (.ssh.ip as $ip | $online | index($ip)))
      | [.hostName, .ssh.ip, .dns, (.ssh.port | tostring)] | join(" ")' "$HOSTS_JSON" 2>/dev/null || true
  }

  # Sends the probe and splits what it prints into $ANDROID_DIR/<section>.
  # Returns non-zero, with a row saying why, when nothing came back.
  health_android_probe() {
    local ip="$1" port="$2" user="$3" peers rc section="" line
    peers="$(health_android_peers)"
    date +%s > "$ANDROID_DIR/started"

    # PROBE_PEERS goes in front of the script, as the phone's bash reads it:
    # nothing has to survive ssh's own quoting of a command line.
    { printf 'PROBE_PEERS=%q\n' "$peers"; cat "$ANDROID_PROBE"; } \
      | timeout 180 ssh "''${SSH_OPTS[@]}" -p "$port" "$user@$ip" bash -s \
        > "$ANDROID_DIR/raw" 2> "$ANDROID_DIR/stderr" && rc=0 || rc=$?

    while IFS= read -r line; do
      # Output that ended without a newline has the next "@@" glued to its
      # last line: the part before it still belongs to the section before.
      if [[ "$line" =~ ^(.+)(@@\ [a-z0-9-]+)$ ]]; then
        [ -z "$section" ] || printf '%s\n' "''${BASH_REMATCH[1]}" >> "$ANDROID_DIR/$section"
        line="''${BASH_REMATCH[2]}"
      fi
      case "$line" in
        "@@ "*)
          section="''${line#@@ }"
          # Names are the probe's own; anything else is not a file to write.
          case "$section" in *[!a-z0-9-]* | "") section=""; continue ;; esac
          : > "$ANDROID_DIR/$section"
          ;;
        *) [ -z "$section" ] || printf '%s\n' "$line" >> "$ANDROID_DIR/$section" ;;
      esac
    done < "$ANDROID_DIR/raw"

    if [ ! -s "$ANDROID_DIR/id" ]; then
      arow fail phone "probe" "it ran nothing (exit $rc): $(tail -n 1 "$ANDROID_DIR/stderr" 2>/dev/null)"
      return 1
    fi
    if [ "$rc" = 124 ]; then
      arow warn phone "probe" "stopped after 3 minutes; what it found so far is below"
    fi

    # The root half: without it, only the SSH user's checks have anything.
    # Refused (samsung's Magisk had never allowed Nixup's app): what to do.
    if [ ! -e "$ANDROID_DIR/module" ]; then
      local why
      why="$(asec root | tail -n 1)"
      if grep -qi "permission denied" <<< "$(asec root)"; then
        why="$why — Magisk refuses root to the SSH user: allow Nixup's app in Magisk's Superuser list"
      fi
      arow fail phone "root" "su gave no root: $why"
    fi
    return 0
  }

  # ---------------------------------------------------------------------------
  # What the probe found.
  # ---------------------------------------------------------------------------

  # The phone's clock against this machine's. A few seconds is normal; a
  # minute breaks one-time codes, and more breaks TLS.
  health_android_clock() {
    local phone started diff
    phone="$(asec1 now)"
    started="$(cat "$ANDROID_DIR/started")"
    is_int "$phone" || return 0
    diff=$(( phone - started ))
    [ "$diff" -lt 0 ] && diff=$(( -diff ))
    if [ "$diff" -gt 3600 ]; then
      arow fail device "clock" "$(human_duration "$diff") off from $CURRENT_HOST's"
    elif [ "$diff" -gt 60 ]; then
      arow warn device "clock" "$(human_duration "$diff") off from $CURRENT_HOST's"
    else
      arow pass device "clock" "within a minute of $CURRENT_HOST's"
    fi
  }

  # Nixup itself: its Magisk module, the last build, the profile it applies.
  health_android_nixup() {
    local module desc gen when last
    [ -e "$ANDROID_DIR/module" ] || return 0
    module="$(asec module)"

    if ! grep -qx installed <<< "$module"; then
      arow fail nixup "magisk module" "not installed: /data/adb/modules/nixup"
      return 0
    elif grep -qx disabled <<< "$module"; then
      arow fail nixup "magisk module" "turned off in Magisk — nothing of the config runs after a reboot"
    elif grep -qx remove <<< "$module"; then
      arow fail nixup "magisk module" "marked for removal at the next reboot"
    else
      arow pass nixup "magisk module" "on"
    fi
    if grep -qx update <<< "$module"; then
      arow warn nixup "update" "a new Nixup is installed and waits for a reboot"
    fi

    read -r gen when < <(asec generation) || true
    if [ -n "''${gen:-}" ]; then
      arow pass nixup "generation" "$gen, made $(relative_time "@''${when:-0}")"
    else
      arow warn nixup "generation" "none yet: nothing was built for this phone"
    fi

    # The newest build attempt (apply.log), then the module's own line, which
    # every apply — at boot too — rewrites with how it went.
    last="$(asec applylog | tail -n 1)"
    desc="$(sed -n 's/^description //p' <<< "$module")"
    if [[ "$last" == *FAILED:* ]]; then
      arow fail nixup "last build" "''${last#*FAILED: }"
    elif [[ "$desc" == ✘* ]]; then
      arow fail nixup "last apply" "''${desc#✘ }"
    else
      arow pass nixup "last apply" "''${desc#✔ }"
    fi

    if ! jq -e '.android' "$ANDROID_DIR/profile" >/dev/null 2>&1; then
      arow fail nixup "profile" "no profile.json in /data/adb/nixup: nothing was applied yet"
    fi
  }

  # Each Nixup unit (systemd.services on the phone).
  health_android_units() {
    local name sup main status supm mainm stop lastline spec type wanted now code count=0
    local seen="" hint adb
    [ -e "$ANDROID_DIR/units" ] || return 0
    now="$(asec1 now)"
    is_int "$now" || now="$(date +%s)"

    while IFS=$'\x1f' read -r name sup main status supm mainm stop lastline spec; do
      [ -n "$name" ] || continue
      count=$((count + 1))
      seen="$seen $name"
      is_int "$supm" || supm=0
      is_int "$mainm" || mainm=0
      type="$(jq -r '.type // "simple"' <<< "$spec" 2>/dev/null || echo simple)"
      wanted="$(jq -r 'if .wanted == false then "no" else "yes" end' <<< "$spec" 2>/dev/null || echo yes)"

      if [ "$type" = oneshot ]; then
        case "$status" in
          ok) arow pass unit "$name" "ran, ok" ;;
          failed) arow fail unit "$name" "failed: $lastline" ;;
          *) if [ "$wanted" = no ]; then arow skip unit "$name" "not started: nothing wants it"
             else arow warn unit "$name" "has not run since the last build or boot"; fi ;;
        esac
        continue
      fi

      # The exit code of the last stop ("… <name>: stopped (1)"). Details end
      # with the log's last line: the table keeps a detail's end.
      code="$(sed -n 's/.*: stopped (\([0-9-]*\))$/\1/p' <<< "$stop")"
      if [ "$main" = 1 ]; then
        # main.pid is rewritten at every start, supervisor.pid once: a
        # program younger than its loop was started again.
        if [ "$mainm" -gt $(( supm + 5 )) ] && [ $(( now - mainm )) -lt 3600 ]; then
          arow warn unit "$name" "running, started again $(human_duration $(( now - mainm ))) ago''${code:+ (it ended with $code)}"
        else
          arow pass unit "$name" "running for $(human_duration $(( now - mainm )))"
        fi
      elif [ "$sup" = 1 ]; then
        arow fail unit "$name" "keeps stopping''${code:+, exit $code}: $lastline"
      elif [ "$wanted" = no ]; then
        arow skip unit "$name" "not started: nothing wants it"
      else
        arow fail unit "$name" "not running''${code:+, exit $code}''${lastline:+: $lastline}"
      fi
    done < "$ANDROID_DIR/units"

    # A unit of the profile with no folder on the phone was never set up: a
    # build over ssh applies the profile but skips units, apps and settings
    # (Nixup's engine prints nothing there). Over adb it does them all.
    adb="$(jq -r '.android.adb.port // 5555' "$ANDROID_DIR/profile" 2>/dev/null || echo 5555)"
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      case " $seen " in *" $name "*) continue ;; esac
      count=$((count + 1))
      hint="matrix build $ANDROID_HOST adb:$ANDROID_IP:$adb"
      arow fail unit "$name" "never set up — $hint"
    done < <(jq -r '(.android.units // {}) | keys[]' "$ANDROID_DIR/profile" 2>/dev/null || true)

    [ "$count" -gt 0 ] || arow skip unit "units" "the phone has none"
  }

  # Tailscale as the phone's own daemon sees itself.
  health_android_tailscale() {
    local ts state health
    [ -e "$ANDROID_DIR/module" ] || return 0
    ts="$(asec tailscale)"
    if ! jq -e . >/dev/null 2>&1 <<< "$ts"; then
      arow fail tailscale "status" "tailscaled did not answer on the phone"
      return 0
    fi
    state="$(jq -r '.BackendState // "?"' <<< "$ts")"
    case "$state" in
      Running)
        arow pass tailscale "status" "running as $(jq -r '(.Self.DNSName // "?") | rtrimstr(".")' <<< "$ts")" ;;
      NeedsLogin)
        arow fail tailscale "status" "needs a login: $(jq -r '.AuthURL // "open the Tailscale app"' <<< "$ts")" ;;
      *)
        arow fail tailscale "status" "$state" ;;
    esac
    # Tailscale's own warnings: no home relay, DNS it cannot set, and so on.
    health="$(jq -r '(.Health // []) | join("; ")' <<< "$ts")"
    if [ -n "$health" ]; then
      arow warn tailscale "warnings" "$health"
    fi
  }

  # The network as an app on the phone sees it (the probe's SSH user is an app
  # uid): every PC by its tailnet name and by its address, and the internet.
  health_android_network() {
    local name resolved reach want_ip dns port route rip rroute dev groups count=0 addr status
    groups="$(asec id | sed -n 2p)"
    # The inet group is what lets an Android app open a socket at all.
    if [ -n "$groups" ] && ! grep -qw 3003 <<< "$groups"; then
      arow fail network "network permission" "the SSH user is not in the inet group: the app checks below cannot connect"
    fi

    while IFS=$'\x1f' read -r name resolved reach; do
      [ -n "$name" ] || continue
      count=$((count + 1))
      read -r want_ip dns port < <(jq -r --arg h "$name" \
        '.[] | select(.hostName == $h) | "\(.ssh.ip) \(.dns) \(.ssh.port)"' "$HOSTS_JSON") || true

      # By name: Android's resolver, which tailnet-routes' DNS answers for
      # <tailnet>.ts.net (Element X finds mjolnir this way).
      if [ "$resolved" = "$want_ip" ]; then
        arow pass network "$name by name" "$dns"
      elif [ -z "$resolved" ]; then
        arow fail network "$name by name" "no address for apps — tailnet-routes' DNS"
      else
        arow fail network "$name by name" "$resolved for apps, not $want_ip"
      fi

      # By address: tailnet-routes' interface and Tailscale's SOCKS5 proxy.
      if [[ "$reach" == SSH-* ]]; then
        arow pass network "$name by address" "$want_ip:$port answers"
      else
        route=""
        while IFS=$'\x1f' read -r rip rroute; do
          [ "$rip" = "$want_ip" ] && route="$rroute"
        done < <(asec routes)
        dev="$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<< "$route")"
        # Only bash's reason ("…/dev/tcp/<ip>/<port>: Connection refused").
        reach="''${reach##*: }"
        arow fail network "$name by address" "''${reach:-no answer in 6s}''${dev:+, routed via $dev}"
      fi
    done < <(asec peers)

    if [ "$count" -eq 0 ] && [ "$ANDROID_REACHES" = "[]" ]; then
      arow skip network "the PCs" "it may reach none of them: access $ANDROID_GROUP (machine.access in matrix config $ANDROID_HOST main/matrix)"
    elif [ "$count" -eq 0 ]; then
      arow skip network "the PCs" "none is online on the tailnet"
    fi

    IFS=$'\x1f' read -r addr status < <(asec internet) || true
    if [ -z "''${addr:-}" ]; then
      arow fail network "internet" "public names do not resolve for apps (DNS)"
    elif [[ "''${status:-}" == *" 204"* ]]; then
      arow pass network "internet" "connectivitycheck.gstatic.com answers"
    else
      arow fail network "internet" "connectivitycheck.gstatic.com ($addr): ''${status:-no answer}"
    fi
  }

  # A TCP port of the phone, from here over the tailnet: "ok <first line>" or
  # the error. Whatever the service says first, if anything, within 2s.
  health_android_tcp() {
    # shellcheck disable=SC2016
    timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2" || exit 1; IFS= read -r -t 2 line <&3; printf "ok %s\n" "$line"' \
      _ "$1" "$2" < /dev/null 2>&1 | tr -d '\r' | tail -n 1 || true
  }

  # adb, and every port a Nixup unit listens on, tried from here: Tailscale
  # on the phone passes the tailnet's connections to 127.0.0.1, so this is
  # the way the PCs reach MPD (rmpc, mpd-mpris, the music mirror) and adb.
  health_android_ports() {
    local ip="$1" want have adbd unit port answer stats songs updated
    [ -e "$ANDROID_DIR/module" ] || return 0

    want="$(jq -r '.android.adb.port // empty' "$ANDROID_DIR/profile" 2>/dev/null || true)"
    have="$(asec adb | sed -n 's/^port //p')"
    adbd="$(asec adb | sed -n 's/^adbd //p')"
    if [ -n "$want" ]; then
      answer="$(health_android_tcp "$ip" "$want")"
      if [ "$adbd" != running ]; then
        arow fail network "adb" "adbd is ''${adbd:-not running}"
      elif [ "$have" != "$want" ]; then
        arow fail network "adb" "on port ''${have:-none}, the config says $want"
      elif [[ "$answer" != ok* ]]; then
        arow fail network "adb" "port $want does not answer from $CURRENT_HOST: ''${answer:-no answer in 5s}"
      else
        arow pass network "adb" "port $want answers from $CURRENT_HOST"
      fi
    fi

    while IFS=$'\x1f' read -r unit port; do
      [ -n "$unit" ] || continue
      # tailscaled's own ports are proxies for the phone's apps, not services.
      [ "$unit" = tailscaled ] && continue
      answer="$(health_android_tcp "$ip" "$port")"
      if [[ "$answer" == "ok OK MPD"* ]]; then
        # MPD: and is its library there (the SD card, the music mirror)?
        # shellcheck disable=SC2016
        stats="$(timeout 5 bash -c 'exec 3<>"/dev/tcp/$1/$2" || exit 1; printf "stats\nclose\n" >&3; cat <&3' \
          _ "$ip" "$port" < /dev/null 2>/dev/null || true)"
        songs="$(sed -n 's/^songs: //p' <<< "$stats")"
        updated="$(sed -n 's/^db_update: //p' <<< "$stats")"
        if [ "''${songs:-0}" -gt 0 ]; then
          arow pass network "$unit port $port" "''${answer#ok OK }, $songs songs, updated $(relative_time "@''${updated:-0}")"
        else
          arow warn network "$unit port $port" "''${answer#ok OK } answers, but its library is empty — the SD card?"
        fi
      elif [[ "$answer" == ok* ]]; then
        arow pass network "$unit port $port" "answers from $CURRENT_HOST"
      else
        arow fail network "$unit port $port" "not from $CURRENT_HOST: ''${answer:-no answer in 5s}"
      fi
    done < <(asec listen)
  }

  # The phone as a device: battery, storage, how it last started, Android.
  health_android_device_state() {
    local battery level status health temp plugged path df total avail pct props
    local uptime reason release patch age selinux
    [ -e "$ANDROID_DIR/module" ] || return 0

    battery="$(asec battery)"
    if [ -n "$battery" ]; then
      level="$(sed -n 's/^ *level: //p' <<< "$battery")"
      status="$(sed -n 's/^ *status: //p' <<< "$battery")"
      health="$(sed -n 's/^ *health: //p' <<< "$battery")"
      temp="$(sed -n 's/^ *temperature: //p' <<< "$battery")"
      is_int "$level" || level=100
      is_int "$temp" || temp=0
      plugged="$(grep -Eq '(AC|USB|Wireless|Dock) powered: true' <<< "$battery" && echo yes || echo no)"
      case "$status" in
        2) status=charging ;; 3) status=discharging ;; 4) status="not charging" ;; 5) status=full ;; *) status="?" ;;
      esac
      temp=$(( temp / 10 ))
      case "$health" in
        3) arow fail device "battery" "overheating ($temp°C)" ;;
        4) arow fail device "battery" "dead: it holds no charge" ;;
        5) arow fail device "battery" "over voltage" ;;
        6) arow fail device "battery" "failure" ;;
        7) arow warn device "battery" "too cold ($temp°C)" ;;
        *)
          if [ "$temp" -ge 50 ]; then
            arow fail device "battery" "$level%, $status, $temp°C — too hot"
          elif [ "$temp" -ge 45 ]; then
            arow warn device "battery" "$level%, $status, $temp°C — hot"
          elif [ "$level" -lt 15 ] && [ "$plugged" = no ]; then
            arow warn device "battery" "$level%, $status"
          else
            arow pass device "battery" "$level%, $status, $temp°C"
          fi
          ;;
      esac
    fi

    # The internal storage, and each SD card the config names.
    while IFS=$'\x1f' read -r path df; do
      [ -n "$path" ] || continue
      if [ -z "$df" ]; then
        arow fail device "storage $path" "not there — the SD card is out or not mounted"
        continue
      fi
      read -r _ total _ avail _ <<< "$df"
      if ! is_int "$total" || ! is_int "$avail"; then
        arow skip device "storage $path" "df said: $df"
        continue
      fi
      pct=$(( avail * 100 / (total > 0 ? total : 1) ))
      if [ "$pct" -lt 3 ] || [ "$avail" -lt 1048576 ]; then
        arow fail device "storage $path" "$(human_bytes $(( avail * 1024 ))) free ($pct%) — full"
      elif [ "$pct" -lt 10 ]; then
        arow warn device "storage $path" "$(human_bytes $(( avail * 1024 ))) free ($pct%)"
      else
        arow pass device "storage $path" "$(human_bytes $(( avail * 1024 ))) free of $(human_bytes $(( total * 1024 )))"
      fi
    done < <(asec storage)

    # How the phone last started: Android records why (sys.boot.reason). A
    # crash, a watchdog or a kernel panic restarted it without being asked.
    props="$(asec props)"
    uptime="$(asec1 uptime)"
    uptime="''${uptime%%.*}"
    is_int "$uptime" || uptime=0
    reason="$(sed -n 's/^sys\.boot\.reason=//p' <<< "$props")"
    case "$reason" in
      *panic* | *watchdog* | *wdt* | *crash* | *oops* | *abnormal* | *thermal*)
        arow warn device "last start" "up $(human_duration "$uptime"); restarted by itself ($reason)" ;;
      *)
        arow pass device "last start" "up $(human_duration "$uptime")''${reason:+ ($reason)}" ;;
    esac

    # Android's security patch: crDroid brings a new one about each month.
    release="$(sed -n 's/^ro\.build\.version\.release=//p' <<< "$props")"
    patch="$(sed -n 's/^ro\.build\.version\.security_patch=//p' <<< "$props")"
    if [ -n "$patch" ]; then
      age="$(days_until "$patch")"
      age=$(( 0 - age ))
      if [ "$age" -gt 90 ]; then
        arow warn device "android" "Android $release, security patch $patch ($age days old)"
      else
        arow pass device "android" "Android $release, security patch $patch"
      fi
    fi

    selinux="$(asec1 selinux)"
    case "$selinux" in
      Enforcing) arow pass device "selinux" "enforcing" ;;
      "") : ;;
      *) arow warn device "selinux" "$selinux — Android's sandboxing of apps is off" ;;
    esac
  }

  # The apps the profile asks for, against the ones installed: missing ones,
  # removed ones that came back, and battery exemptions Android dropped.
  health_android_apps() {
    local profile="$ANDROID_DIR/profile" installed exempt missing back restricted total
    [ -e "$ANDROID_DIR/module" ] || return 0
    jq -e '.android' "$profile" >/dev/null 2>&1 || return 0

    installed="$(asec packages | sed -n 's/^package://p' | jq -R . | jq -s -c .)"
    if [ "$installed" = "[]" ]; then
      arow skip apps "installed" "pm listed nothing"
      return 0
    fi
    exempt="$(asec deviceidle | cut -d, -f2 | jq -R . | jq -s -c .)"

    total="$(jq -r '[.android.packages // {} | .[] | .[] | if type == "object" then .id else . end] | unique | length' "$profile")"
    missing="$(jq -r --argjson have "$installed" '
      ((.android.apps // {}) | with_entries(select(.value.debloat == true)) | keys) as $gone
      | [.android.packages // {} | .[] | .[] | if type == "object" then .id else . end]
      | unique - $gone - $have | join(", ")' "$profile")"
    if [ -n "$missing" ]; then
      arow warn apps "installed" "not installed: $missing"
    else
      arow pass apps "installed" "all $total apps of the config"
    fi

    back="$(jq -r --argjson have "$installed" '
      [(.android.apps // {}) | to_entries[] | select(.value.debloat == true) | .key]
      | map(select(. as $id | $have | index($id))) | join(", ")' "$profile")"
    [ -z "$back" ] || arow warn apps "removed" "removed by the config, but back: $back"

    # battery = "unrestricted" is Android's battery-saver allow list: without
    # it Android stops the app in the background (Snapcast stops playing).
    restricted="$(jq -r --argjson have "$installed" --argjson exempt "$exempt" '
      [(.android.apps // {}) | to_entries[] | select(.value.battery == "unrestricted") | .key]
      | map(select(. as $id | ($have | index($id)) and (($exempt | index($id)) | not))) | join(", ")' "$profile")"
    if [ -n "$restricted" ]; then
      arow warn apps "battery unrestricted" "may be stopped in the background: $restricted"
    elif jq -e '[(.android.apps // {})[] | select(.battery == "unrestricted")] | length > 0' "$profile" >/dev/null; then
      arow pass apps "battery unrestricted" "as the config says"
    fi
  }

  # Android's and LineageOS's settings tables, and the settings set by a
  # command, against the profile: one warning per setting that differs.
  # Compared the way Nixup compares them: 1 is 1.0, a missing one is unset.
  health_android_settings() {
    local profile="$ANDROID_DIR/profile" phone t file density datasaver location
    local label have want count=0 checked
    [ -e "$ANDROID_DIR/module" ] || return 0
    jq -e '.android.system' "$profile" >/dev/null 2>&1 || return 0

    # { "<table>": { "<key>": "<value>" } } for every table that could be read,
    # in a file: the tables together are too big for one argument.
    rm -f "$ANDROID_DIR"/table-*.json
    for t in global secure system; do
      file="$ANDROID_DIR/settings-$t"
      [ -s "$file" ] && jq -R -s --arg t "$t" '{ ($t): ([split("\n")[] | capture("^(?<key>[^=]+)=(?<value>.*)$")?]
        | map(select(.value != "null")) | from_entries) }' "$file" > "$ANDROID_DIR/table-$t.json"
      file="$ANDROID_DIR/lineage-$t"
      [ -s "$file" ] && jq -R -s --arg t "lineage.$t" '{ ($t): ([split("\n")[] | capture("Row: [0-9]+ name=(?<key>.*?), value=(?<value>.*)$")?]
        | map(select(.value != "NULL" and .value != "null")) | from_entries) }' "$file" > "$ANDROID_DIR/table-lineage-$t.json"
    done
    phone="$ANDROID_DIR/phone-settings.json"
    cat "$ANDROID_DIR"/table-*.json 2>/dev/null | jq -s 'add // {}' > "$phone"

    # The settings set by a command rather than a table.
    density="$(asec density | sed -n 's/^Override density: //p')"
    density="''${density:-$(asec density | sed -n 's/^Physical density: //p')}"
    datasaver="$(asec datasaver | sed -n 's/.*: //p')"
    location="$(asec1 location)"

    checked="$(jq -r --slurpfile ps "$phone" '
      $ps[0] as $p
      | [(.android.system.settings // {}) | to_entries[] | select($p[.key] != null) | .value | to_entries[]
        | select(.value != null)] | length' "$profile")"

    while IFS=$'\x1f' read -r label have want; do
      [ -n "$label" ] || continue
      count=$((count + 1))
      arow warn settings "$label" "''${have:-unset} here, the config says $want"
    done < <(jq -r --slurpfile ps "$phone" \
      --arg density "$density" --arg datasaver "$datasaver" --arg location "$location" '
      def num: try tonumber catch null;
      def same($a; $b): ($a | tostring) == ($b | tostring)
        or (($a | num) as $x | ($b | num) as $y | $x != null and $y != null and $x == $y);
      def option_name($k): ((.android.system.labels // {})[$k] // $k) | ltrimstr("android.settings.");
      $ps[0] as $p
      | . as $root
      | ((.android.system.settings // {}) | to_entries[] | .key as $t | select($p[$t] != null)
          | .value | to_entries[] | select(.value != null) | .key as $k
          | select(same($p[$t][$k]; .value) | not)
          | [($root | option_name("\($t)/\($k)")), ($p[$t][$k] // ""), (.value | tostring)]),
        (.android.system as $s
          | ([ "display.density", $density, $s.density ],
             [ "network.dataSaver", (if $datasaver == "enabled" then "true" elif $datasaver == "disabled" then "false" else "" end), $s.dataSaver ],
             [ "location.enable", $location, $s.location ],
             [ "keyboard.default", ($p.secure.default_input_method // ""), $s.keyboard ])
          | select(.[2] != null and .[1] != "" and (same(.[1]; .[2]) | not))
          | [.[0], .[1], (.[2] | tostring)])
      | join("\u001f")' "$profile" 2>/dev/null || true)

    if [ "$count" -eq 0 ]; then
      arow pass settings "as the config says" "''${checked:-0} settings checked"
    fi
    if [ ! -s "$ANDROID_DIR/lineage-system" ] \
      && jq -e '.android.system.settings | has("lineage.system") or has("lineage.secure") or has("lineage.global")' "$profile" >/dev/null 2>&1; then
      # `content`, the only way to read them, runs Java (app_process), and
      # on a phone where that prints nothing over ssh there is no answer.
      arow skip settings "LineageOS settings" "Android's content command prints nothing over ssh"
    fi
  }
''
