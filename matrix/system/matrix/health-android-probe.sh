# shellcheck shell=bash
# health-android-probe — what `matrix health check-android` asks a phone.
#
# How it works:
#   1. matrix sends it over SSH (`ssh <phone> bash -s`), with PROBE_PEERS in
#      front: the PCs the phone should reach. The SSH login is already in
#      Seraph's view of the phone (/nix, Seraph's /etc, /run and /var), as
#      Termux's app user, so its connections go the way an app's do.
#   2. As that user: does every PC answer by its tailnet name and address,
#      and does the internet work, as an app sees them.
#   3. Once as root (one `su`, through nixup-shell, or seraph-shell on a
#      phone from before the rename): Nixup's module, last build and units,
#      Tailscale, routes, adb, battery, storage, Android, the apps and
#      settings the profile asks for.
#   4. It only collects. It prints sections ("@@ <name>", then lines) and the
#      PC decides what is broken, so all the judging is in one place
#      (health-android-script.nix) and nothing is needed on the phone but
#      bash, Seraph's shell tools, Android's own commands and root.
#
# By hand:  ssh logos bash -s < matrix/system/matrix/health-android-probe.sh

# One line per PC: "<name> <tailnet address> <tailnet name> <ssh port>".
PROBE_PEERS="${PROBE_PEERS:-}"

section() { printf '@@ %s\n' "$1"; }

# The address a name has for an app. Android's own ping asks Android's
# resolver, as every app does (not /etc/resolv.conf, which Seraph's glibc
# programs read), and prints the address before it sends anything; whether
# the ping is answered does not matter.
resolve() {
  /system/bin/ping -c 1 -W 1 "$1" 2>/dev/null | sed -n '1s/^PING [^(]*(\([^)]*\)).*/\1/p'
}

# The first line an address:port says (an SSH server says its version), or
# the error that stopped the connection. The bash -c scripts here are
# single-quoted on purpose: they get their values as $1 and $2.
# shellcheck disable=SC2016
first_line() {
  timeout 6 bash -c 'exec 3<>"/dev/tcp/$1/$2" || exit 1; IFS= read -r -t 5 line <&3; printf "%s\n" "$line"' \
    _ "$1" "$2" < /dev/null 2>&1 | tr -d '\r' | tail -n 1
}

# The status line of a plain HTTP request: connectivitycheck answers 204.
# shellcheck disable=SC2016
http_status() {
  timeout 8 bash -c 'exec 3<>"/dev/tcp/$1/80" || exit 1
    printf "GET /generate_204 HTTP/1.0\r\nHost: %s\r\n\r\n" "$2" >&3
    IFS= read -r -t 6 line <&3; printf "%s\n" "$line"' _ "$1" "$2" < /dev/null 2>&1 | tr -d '\r' | tail -n 1
}

alive() { [ -n "$1" ] && [ -d "/proc/$1" ]; }

# A unit is running when its supervisor loop is alive and so is the program
# the loop started (main.pid); a loop without its program is waiting to start
# it again. Nixup's engine decides the same way (Units.kt), its loops marked
# nixup-unit:<name> (seraph-unit:<name> before the rename).
supervisor() {
  local p
  p="$(cat "$1/supervisor.pid" 2>/dev/null)"
  alive "$p" && tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -qE "(nixup|seraph)-unit:$2( |$)"
}
running() { supervisor "$1" "$2" && alive "$(cat "$1/main.pid" 2>/dev/null)"; }

# --- The root half: in Seraph's view, as root. $1 is the SSH user's uid, the
# rest the PCs' addresses.
root_probe() {
  local uid D M last u name sup main f laddr st inode pid fd link bin ip p t kv
  uid="$1"
  shift
  # Nixup's folder and Magisk module; Seraph's names on a phone from before
  # the rename (/data/adb/seraph is a link to /data/adb/nixup there).
  D=/data/adb/nixup
  [ -d "$D" ] || D=/data/adb/seraph
  M=/data/adb/modules/nixup
  [ -d "$M" ] || M=/data/adb/modules/seraph

  # Android's commands that run Java (content, and settings or pm on some
  # builds) need the variables init gives every process; Seraph's login gives
  # none of them.
  while IFS= read -r -d '' kv; do
    case "$kv" in
      BOOTCLASSPATH=* | DEX2OATBOOTCLASSPATH=* | SYSTEMSERVERCLASSPATH=* | ANDROID_*=*) export "${kv?}" ;;
    esac
  done < /proc/1/environ

  section module
  [ -d "$M" ] && echo installed
  [ -e "$M/disable" ] && echo disabled
  [ -e "$M/remove" ] && echo remove
  [ -d /data/adb/modules_update/nixup ] || [ -d /data/adb/modules_update/seraph ] && echo update
  sed -n 's/^description=/description /p' "$M/module.prop" 2>/dev/null

  section generation
  last="$(cat "$D/generations/last" 2>/dev/null)"
  [ -n "$last" ] && printf '%s %s\n' "$last" "$(stat -c %Y "$D/generations/$last" 2>/dev/null)"

  # The newest build's outcome: a FAILED line after the last Generation line.
  # A build refused because another one was running says nothing about either.
  section applylog
  cat "$D/apply.log.old" "$D/apply.log" 2>/dev/null | grep -aE 'FAILED:|Generation [0-9]+' \
    | grep -avF 'FAILED: another one is running' | tail -n 1

  section profile
  cat "$D/profile.json" 2>/dev/null
  echo

  # Caught between two tries is not the same as stopping every time: look again
  # once the longest usual wait (RestartSec 10) is over.
  for u in "$D"/units/*/; do
    u="${u%/}"
    supervisor "$u" "${u##*/}" && ! running "$u" "${u##*/}" && { sleep 12; break; }
  done

  # name, supervisor (1/0), program (1/0), oneshot status, loop started, program
  # started (epoch), last "stopped (code)" line, last log line, spec.json.
  section units
  for u in "$D"/units/*/; do
    u="${u%/}"
    name="${u##*/}"
    [ -f "$u/spec.json" ] || continue
    sup=0 main=0
    supervisor "$u" "$name" && sup=1
    running "$u" "$name" && main=1
    printf '%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "$name" "$sup" "$main" \
      "$(cat "$u/status" 2>/dev/null)" \
      "$(stat -c %Y "$u/supervisor.pid" 2>/dev/null || echo 0)" \
      "$(stat -c %Y "$u/main.pid" 2>/dev/null || echo 0)" \
      "$(grep -a ': stopped (' "$u/log" 2>/dev/null | tail -n 1)" \
      "$(grep -av '^[[:space:]]*$' "$u/log" 2>/dev/null | tail -n 1 | tr -d '\037')" \
      "$(tr -d '\n' < "$u/spec.json")"
  done

  # Every TCP port something listens on, and the ones each unit's program
  # listens on: the PC tries those from outside, over the tailnet.
  declare -A port_of=()
  for f in /proc/net/tcp /proc/net/tcp6; do
    while read -r _ laddr _ st _ _ _ _ _ inode _; do
      [ "$st" = 0A ] && port_of[$inode]=$((16#${laddr##*:}))
    done < <(tail -n +2 "$f" 2>/dev/null)
  done
  section ports
  printf '%s\n' "${port_of[@]}" | sort -un
  section listen
  for u in "$D"/units/*/; do
    u="${u%/}"
    pid="$(cat "$u/main.pid" 2>/dev/null)"
    alive "$pid" || continue
    for fd in /proc/"$pid"/fd/*; do
      link="$(readlink "$fd" 2>/dev/null)"
      case "$link" in
        socket:\[*\])
          inode="${link#socket:[}"
          inode="${inode%]}"
          [ -n "${port_of[$inode]:-}" ] && printf '%s\037%s\n' "${u##*/}" "${port_of[$inode]}"
          ;;
      esac
    done
  done | sort -u

  section adb
  printf 'port %s\n' "$(getprop service.adb.tcp.port)"
  printf 'adbd %s\n' "$(getprop init.svc.adbd)"

  # The CLI from the Tailscale package that is running (it is on no PATH):
  # tailscaled's own command line names it. Else the units' scripts, where
  # spec.json writes each / as \/.
  section tailscale
  bin=""
  pid="$(cat "$D/units/tailscaled/main.pid" 2>/dev/null)"
  alive "$pid" && bin="$(tr '\0' '\n' < "/proc/$pid/cmdline" | sed -n '1s#/[^/]*$##p')"
  [ -x "$bin/tailscale" ] || bin="$(sed 's#\\/#/#g' "$D"/units/tailscaled*/start.sh "$D"/units/tailscaled*/spec.json 2>/dev/null \
    | grep -ao '/nix/store/[^/"]*-tailscale-[^/"]*/bin' | head -n 1)"
  # Its JSON ends without a newline, which would glue the next "@@" to it.
  [ -x "$bin/tailscale" ] && "$bin/tailscale" --socket=/run/tailscale/tailscaled.sock status --json 2>/dev/null
  echo

  # Where an app's connection to each PC goes: through tailnet-routes'
  # interface, or out to the internet, where it never arrives.
  section routes
  for ip in "$@"; do
    printf '%s\037%s\n' "$ip" "$(ip route get "$ip" uid "$uid" 2>&1 | head -n 1)"
  done

  section battery
  dumpsys battery 2>/dev/null

  section props
  for p in ro.product.model ro.build.version.release ro.build.version.security_patch ro.modversion sys.boot.reason; do
    printf '%s=%s\n' "$p" "$(getprop "$p")"
  done

  section selinux
  getenforce 2>/dev/null

  section uptime
  cut -d' ' -f1 /proc/uptime

  # The internal storage, and each SD card the profile names (/storage/XXXX-XXXX):
  # one that is not there leaves MPD and the music mirror without their folder.
  section storage
  for p in /data $(grep -ao '/storage/[0-9A-F]\{4\}-[0-9A-F]\{4\}' "$D/profile.json" 2>/dev/null | sort -u); do
    if [ -d "$p" ]; then
      printf '%s\037%s\n' "$p" "$(df -Pk "$p" 2>/dev/null | tail -n 1)"
    else
      printf '%s\037\n' "$p"
    fi
  done

  section packages
  pm list packages --user 0 2>/dev/null

  section deviceidle
  cmd deviceidle whitelist 2>/dev/null

  for t in global secure system; do
    section "settings-$t"
    settings --user 0 list "$t" 2>/dev/null
    section "lineage-$t"
    content query --uri "content://lineagesettings/$t" --projection name:value 2>/dev/null
  done

  section density
  wm density 2>/dev/null
  section datasaver
  cmd netpolicy get restrict-background 2>/dev/null
  section location
  cmd location is-location-enabled 2>/dev/null
}

main() {
  local name ip dns port web addr
  local -a ips=()

  section id
  id -u
  id -G

  section now
  date +%s

  # name, the address its tailnet name has for apps, what its SSH port says.
  section peers
  while read -r name ip dns port; do
    [ -n "$name" ] || continue
    ips+=("$ip")
    printf '%s\037%s\037%s\n' "$name" "$(resolve "$dns")" "$(first_line "$ip" "$port")"
  done <<< "$PROBE_PEERS"

  section internet
  web=connectivitycheck.gstatic.com
  addr="$(resolve "$web")"
  printf '%s\037%s\n' "$addr" "$([ -n "$addr" ] && http_status "$addr" "$web")"

  # Everything else as root, in one su: Magisk may show a notice for each.
  # The newest nixup-shell, as Nixup's own terminal finds it: an update
  # waiting for a reboot is the one that will run. seraph-shell on a phone
  # from before the rename. (Its old path alone made su end with 127 on
  # every phone moved to Nixup: no root half at all.)
  section root
  if ! command -v su >/dev/null 2>&1; then
    echo "no su on PATH"
    return 0
  fi
  # The root half goes as its functions' source (declare -f), not as a quoted
  # heredoc: it is code shellcheck checks like the rest.
  {
    declare -f section alive supervisor running root_probe
    echo 'root_probe "$@" < /dev/null'
  } | su -c "for s in /data/adb/modules_update/nixup/system/bin/nixup-shell /data/adb/modules/nixup/system/bin/nixup-shell /data/adb/modules_update/seraph/system/bin/seraph-shell /data/adb/modules/seraph/system/bin/seraph-shell; do [ -f \$s ] && exec sh \$s bash -s $(id -u) ${ips[*]}; done; echo 'no nixup-shell in /data/adb/modules'" 2>&1 \
    || echo "su ended with $?"
}

# The script itself comes in on stdin: everything runs from inside main, read
# whole before it starts, so no command in it can read the rest as its input.
main < /dev/null
