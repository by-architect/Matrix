# android.sh — matrix monitor's agent for an Android phone run by Nixup
# (once Seraph).
#
# Sent over SSH when the screen connects (hub.rs) into
# ~/.cache/matrix-monitor/ and run from there: nothing is installed. It runs
# as the SSH user, and as root (`su`, which the SSH user may use, as
# nixup-rebuild does) for what only root may read: every process of the
# phone, every socket and the app it belongs to, Nixup's services and logs,
# the disks and their folders, the security state.
#
# Root works in Android's own view of the phone (init's mount namespace:
# Magisk's su --mount-master), not in the view of the SSH session: Nixup's
# sshd runs in a view of its own, made when it started, where /home is
# Nixup's and an SD card mounted later is missing. This user's files are
# inside that view, not where root looks: root reads them, its own script
# too, through /proc/<this script>/root. Its stdin is empty: Android's
# services refuse a file from that view handed to them as one (cmd, dumpsys).
#
# It understands nothing it sends. It runs commands and sends what they
# printed, in sections ("@@name" lines), as {"t":"raw"} lines; the screen
# parses them (android.rs) with the same parsers as a NixOS machine's agent.
#
#   fast   every 2s: CPU, memory, load, network and disk counters, battery,
#          temperatures — files any user may read
#   slow   every 6s, as root: every process, sockets, Nixup's services,
#          disks, the download folders, the network's neighbours, what
#          Nixup's logs, the wrong-PIN log and Magisk's added; Tailscale every other
#          time, the processes' command lines, the Wi-Fi and the DNS servers
#          every fifth, the disks' top folders every tenth
#   facts  at the start, every 5 minutes, and when the screen asks ("facts"
#          on stdin): Android's version and security state, root grants, the
#          app list, the SSH server's settings and keys, Syncthing's folders,
#          Wi-Fi, the battery
#   kill   when the screen asks ("kill <id> <pid> <TERM|KILL>" on stdin): the
#          signal to that process, as root, and a reply that says how it went
#   state  when the Commands tab asks ("state" on stdin): where its switches
#          are — the settings behind them, the hotspot, the screen, the
#          flashlight, a screen recording
#   act    when the Commands tab runs one ("act <id> <name> <base64>" on
#          stdin): those commands, as root, and a reply with what they printed
#
# It ends when the screen goes: stdin closes, or a write fails.

HOST="${1:-phone}"
DIR="$HOME/.cache/matrix-monitor"
mkdir -p "$DIR"
ROOT="$DIR/root.sh"
SID=$$

# Text as the inside of a JSON string: \ and " escaped, tabs and newlines
# written out, other control characters dropped.
json_text() {
  tr -d '\000-\010\013-\037' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' | tr '\n' '\001' | sed 's/\x01/\\n/g'
}

raw() {
  printf '{"t":"raw","part":"%s","text":"' "$1"
  json_text
  printf '"}\n'
}

# The root half, run by `su … sh`: Android's own sh and toybox, no /nix.
cat > "$ROOT" <<'ROOT'
part=$1 sid=$2 ts=$3 home=$4 host=$5 every=$6
# Nixup's folder; Seraph's on a phone not moved to Nixup yet.
S=/data/adb/nixup
[ -d $S ] || S=/data/adb/seraph
# This user's own files, as root reaches them: through the agent's root.
U=/proc/$sid/root$home
STATE=$S/tmp/matrix-monitor/$sid
[ -d "$STATE" ] || mkdir -p "$STATE"
# Starting a program costs a phone tens of milliseconds: each step below
# reads many files with one command and leaves the picking apart to the
# screen, and the shell's own read, test and echo do the rest.

# What each log gained since this session last asked: its new bytes, after
# "@@log <name> <first>"; the first time, its last <max> bytes. One stat for
# every log's size; a log that did not grow costs nothing.
logs() {
  set -- $(stat -c '%s %n' $S/apply.log $S/units/*/log "$U/.local/share/matrix/$host-password.json" /cache/magisk.log 2> /dev/null)
  while [ $# -ge 2 ]; do
    size=$1 path=$2
    shift 2
    case $path in
      $S/apply.log) name=apply max=65536 ;;
      $S/units/sshd/log) name=sshd max=32768 ;;
      # tailscaled's own lines: who the tailnet's rules kept out is among them.
      $S/units/tailscaled/log) name=unit-tailscaled max=65536 ;;
      $S/units/*/log) name=${path%/log}; name=unit-${name##*/} max=16384 ;;
      */magisk.log) name=magisk max=65536 ;;
      *) name=password max=32768 ;;
    esac
    off=$STATE/$name.off
    if [ -f "$off" ]; then read -r o < "$off"; first=0; else first=1; o=$((size > max ? size - max : 0)); fi
    [ "$size" -lt "${o:-0}" ] && o=0
    [ "$first" = 0 ] && [ "$size" = "$o" ] && continue
    echo "@@log $name $first"
    [ "$size" -gt "$o" ] && tail -c +$((o + 1)) "$path" 2> /dev/null | head -c 262144
    echo
    echo "$size" > "$off"
  done
}

case $part in
  slow)
    # Every process of the phone; their whole command lines every fifth
    # round (reading them takes a phone a second), kept by the screen.
    echo @@ps
    ps -A -o PID,PPID,UID,RSS,TIME+,ETIME,NAME
    if [ "$every" != 0 ]; then
      echo @@args
      ps -A -o PID,ARGS
      echo @@wifi
      cmd wifi status 2> /dev/null | head -n 12
      # Its networks, each with its DNS servers, and which one it uses.
      echo @@networks
      dumpsys connectivity 2> /dev/null | grep -E '^ *(Active default network:|NetworkAgentInfo[{])'
    fi
    echo @@ss-est
    ss -H -tinpe state established
    echo @@ss-listen
    ss -H -tulnpe
    # Each service's files, all at once: what it is, its state, its
    # processes, when its process started.
    echo @@units
    grep -H -o -E '"(type|wanted|description)":("[^"]*"|[a-z]+)' $S/units/*/spec.json 2> /dev/null
    grep -H . $S/units/*/status $S/units/*/main.pid $S/units/*/supervisor.pid 2> /dev/null
    stat -c '%n|%Y' $S/units/*/main.pid 2> /dev/null
    echo @@links
    ip -o link 2> /dev/null
    echo @@neigh
    ip neigh 2> /dev/null
    echo @@route
    ip route show table all 2> /dev/null | grep '^default via'
    # The phone's storage and each SD card: name|type|block size|blocks|free.
    echo @@disks
    stat -f -c '%n|%T|%S|%b|%f' /data /mnt/media_rw/* 2> /dev/null
    # The download folders' files: mtime|size|type|path.
    echo @@downloads
    stat -c '%Y|%s|%F|%n' /data/media/0/Download/* /mnt/media_rw/*/Download/* 2> /dev/null
    if [ "$every" = 2 ]; then
      echo @@folders
      for d in /data/media/0 /mnt/media_rw/*; do
        [ -d "$d" ] || continue
        echo "#$d"
        for f in "$d"/*/; do [ -d "$f" ] && { f=${f%/}; echo "${f##*/}"; }; done
      done
    fi
    # Nixup's build log, sshd's, every service's (the screen keeps the
    # supervisor's dated lines), password-watch's wrong PINs, and Magisk's
    # log, which has the apps it refused root.
    logs
    if [ "$ts" = 1 ]; then
      echo @@tailscale
      # When the SSH user has no tailscale command: the one next to the
      # running tailscaled, run inside that service's own view, where /nix
      # and tailscaled's socket are.
      pid=$(cat $S/units/tailscaled/main.pid 2> /dev/null)
      exe=$(readlink /proc/$pid/exe 2> /dev/null)
      case $exe in
        */nix/store/*)
          exe=/nix/${exe#*/nix/}
          chroot /proc/$pid/root "${exe%/*}/tailscale" --socket=/run/tailscale/tailscaled.sock status --json 2> /dev/null
          ;;
      esac
      echo
    fi
    ;;
  facts)
    # Sessions that ended a day ago leave nothing behind.
    find $S/tmp/matrix-monitor -mindepth 1 -maxdepth 1 -mmin +1440 -exec rm -rf {} + 2> /dev/null
    echo @@props
    getprop | grep -E '^\[(ro\.build\.version\.(release|sdk|security_patch)|ro\.build\.display\.id|ro\.product\.(manufacturer|model)|ro\.boot\.(verifiedbootstate|flash\.locked|vbmeta\.device_state)|ro\.crypto\.(state|type)|(service|persist)\.adb\.tcp\.port)\]'
    echo @@selinux
    getenforce
    echo @@magisk
    magisk -v 2> /dev/null
    echo @@policies
    magisk --sqlite "SELECT uid,policy,until FROM policies" 2> /dev/null
    echo @@packages
    cmd package list packages -U 2> /dev/null
    echo @@sshd
    grep -iE '^[[:space:]]*(port|listenaddress|passwordauthentication|kbdinteractiveauthentication|permitrootlogin|pubkeyauthentication|allowusers|authorizedkeysfile)[[:space:]]' $S/etc/ssh/sshd_config 2> /dev/null
    echo @@keys
    # The config's keys, and the login user's own file (as the user sees its path).
    for f in $S/etc/ssh/authorized_keys.d/*; do
      [ -f "$f" ] && echo "$(stat -c %Y "$f")|$(grep -cvE '^[[:space:]]*(#|$)' "$f")|$f"
    done
    f=$U/.ssh/authorized_keys
    [ -f "$f" ] && echo "$(stat -c %Y "$f")|$(grep -cvE '^[[:space:]]*(#|$)' "$f")|$home/.ssh/authorized_keys"
    # Which manager the phone has (Nixup, or Seraph before it), its build.
    echo @@manager
    for m in /data/adb/modules/nixup /data/adb/modules/seraph; do
      [ -f $m/module.prop ] && { grep -E '^(name|version|versionCode)=' $m/module.prop; break; }
    done
    echo "generation=$(cat $S/generations/last 2> /dev/null)"
    echo "applied=$(stat -c %Y $S/profile.json 2> /dev/null)"
    echo "data=$S"
    # Syncthing's folders and devices, from its config: what it shares with whom.
    echo @@syncthing
    grep -E '<folder |</folder>|<device ' $S/var/lib/syncthing/config.xml 2> /dev/null
    echo @@wifi
    cmd wifi status 2> /dev/null | head -n 12
    echo @@battery
    dumpsys battery 2> /dev/null
    echo @@settings
    for k in adb_enabled adb_wifi_enabled development_settings_enabled; do
      echo "$k=$(settings get global $k 2> /dev/null)"
    done
    ;;
  state)
    # Where the Commands tab's switches are: the settings behind them (only
    # those), and what has no setting, as key=value.
    echo @@settings
    settings list global 2> /dev/null | grep -E '^(wifi_on|bluetooth_on|mobile_data[0-9]*|airplane_mode_on|zen_mode|adb_enabled|adb_wifi_enabled|low_power)='
    settings list secure 2> /dev/null | grep -E '^(location_mode|ui_night_mode|night_display_activated)='
    settings list system 2> /dev/null | grep -E '^(accelerometer_rotation|screen_brightness_mode|screen_off_timeout)='
    echo "adb_tcp_port=$(getprop service.adb.tcp.port)"
    echo "hotspot=$(dumpsys tethering 2> /dev/null | grep -cE '^ *(wlan|softap|ap_br_wlan|ap_br_softap)[0-9]+ - TetheredState')"
    echo "data_saver=$(cmd netpolicy get restrict-background 2> /dev/null)"
    echo "screen=$(dumpsys power 2> /dev/null | grep -m1 'mWakefulness=')"
    echo "recording=$(pidof screenrecord)"
    for l in /sys/class/leds/flashlight /sys/class/leds/led:switch_0; do
      [ -e "$l/brightness" ] && { echo "torch=$(cat "$l/brightness")"; break; }
    done
    ;;
esac
ROOT

# Root in Android's own view where su can (Magisk); plain su elsewhere.
if su -mm -c true < /dev/null > /dev/null 2>&1; then SU="su -mm"; else SU="su"; fi
as_root() { $SU -c "sh '/proc/$SID/root$ROOT' $*" < /dev/null 2> /dev/null; }

# Tailscale, asked as this user where its command is on the PATH (Nixup's
# view has it, and tailscaled's socket answers anyone's status); else root
# asks it (above).
TS=
if command -v tailscale > /dev/null 2>&1 && [ -S /run/tailscale/tailscaled.sock ]; then
  TS="tailscale --socket=/run/tailscale/tailscaled.sock"
fi

# grep, not cat: in Nixup's view grep starts ten times faster.
fast() {
  {
    echo @@uptime; grep '' /proc/uptime
    echo @@loadavg; grep '' /proc/loadavg
    # The cpu lines only: the interrupt counters after them run to pages.
    echo @@stat; grep '^cpu' /proc/stat
    echo @@meminfo; grep '' /proc/meminfo
    # Whole disks only, not the dozens of ram, loop and dm devices.
    echo @@diskstats; grep -E ' (sd[a-z]+|mmcblk[0-9]+|nvme[0-9]+n[0-9]+|vd[a-z]+) ' /proc/diskstats
    echo @@netdev; grep '' /proc/net/dev
    # One grep each, not a cat per file: a phone has dozens of sensors.
    echo @@thermal; grep -H . /sys/class/thermal/thermal_zone*/type /sys/class/thermal/thermal_zone*/temp
    echo @@power
    grep -H . /sys/class/power_supply/*/type /sys/class/power_supply/*/capacity /sys/class/power_supply/*/status \
      /sys/class/power_supply/*/online /sys/class/power_supply/*/scope
  } 2> /dev/null | raw fast
}

# slow <tailscale this round> <0, 1: command lines too, 2: and top folders>
slow() {
  {
    root_ts=0
    [ "$1" = 1 ] && [ -z "$TS" ] && root_ts=1
    as_root slow "$SID" "$root_ts" "'$HOME'" "'$HOST'" "$2"
    if [ "$1" = 1 ] && [ -n "$TS" ]; then
      echo @@tailscale
      timeout 5 $TS status --json 2> /dev/null
      echo
    fi
  } | raw slow
}
# Nothing back from root means su refused it (Magisk has not allowed this
# app, the SSH user's): said once, with su's own words, so the screen does
# not take every answer root did not give for something broken. su is asked
# again only then: Magisk may show a notice for each.
facts() {
  out=$(as_root facts "$SID" 0 "'$HOME'" "'$HOST'" 0)
  {
    printf '%s\n' "$out"
    if [ -z "$out" ]; then
      echo @@noroot
      $SU -c true < /dev/null 2>&1 | head -n 2
    fi
  } | raw facts
}
state() { as_root state "$SID" 0 "'$HOME'" "'$HOST'" 0 | raw state; }

# act <id> <name> <base64>: one command of the Commands tab, sent by the
# screen (actions.rs): written here, run as root like the root half above,
# and answered with what it printed and how it ended.
act() {
  case "$1" in *[!0-9]* | '') return ;; esac
  case "$2" in *[!a-z0-9-]* | '') return ;; esac
  f="$DIR/act-$1.sh"
  printf '%s' "$3" | base64 -d > "$f" 2> /dev/null || { rm -f "$f"; return; }
  started=$(date +%s)
  out=$($SU -c "sh '/proc/$SID/root$f'" < /dev/null 2>&1)
  code=$?
  rm -f "$f"
  ok=false
  [ "$code" = 0 ] && ok=true
  printf '{"t":"reply","id":%s,"cmd":"act %s","ok":%s,"err":"","secs":%s,"data":{"code":%s,"text":"' \
    "$1" "$2" "$ok" "$(($(date +%s) - started))" "$code"
  printf '%s' "$out" | json_text
  printf '"}}\n'
}

boot=$(awk -v n="$(date +%s)" '{ printf "%d", n - $1 }' /proc/uptime)
model=$(getprop ro.product.model | tr -d '"\\')
printf '{"t":"hello","v":1,"host":"%s","agent":"android","kind":"android","user":"%s","os":"Android %s · %s","kernel":"%s","boot":%s,"generation":"%s"}\n' \
  "$HOST" "$(id -un)" "$(getprop ro.build.version.release)" "$model" "$(uname -r | tr -d '"\\')" "${boot:-0}" \
  "$($SU -c 'cat /data/adb/nixup/generations/last 2> /dev/null || cat /data/adb/seraph/generations/last' < /dev/null 2> /dev/null | tr -cd '0-9')"

facts
last_facts=$(date +%s)
n=0
while :; do
  fast
  # Slow every third round (6s): Tailscale every other slow one, command
  # lines and the network's names every fifth, the disks' top folders every
  # tenth.
  if [ $((n % 3)) -eq 0 ]; then
    s=$((n / 3))
    slow $((s % 2 == 0 ? 1 : 0)) $((s % 10 == 0 ? 2 : s % 5 == 0 ? 1 : 0))
  fi
  now=$(date +%s)
  if [ $((now - last_facts)) -ge 300 ]; then facts; last_facts=$now; fi
  n=$((n + 1))
  # The pause between rounds, which also listens for the screen.
  if read -r -t 2 line; then
    case $line in
      facts) facts; last_facts=$(date +%s) ;;
      state) state ;;
      act\ *)
        set -- $line
        act "$2" "$3" "$4"
        ;;
      kill\ *)
        set -- $line
        case "$2$3" in
          *[!0-9]* | '') ;;
          *)
            sig=TERM out=
            [ "$4" = KILL ] && sig=KILL
            if [ "$3" -gt 1 ] && out=$($SU -c "kill -$sig $3" < /dev/null 2>&1); then ok=true; else ok=false; fi
            printf '{"t":"reply","id":%s,"cmd":"kill","ok":%s,"data":null,"secs":0,"err":"' "$2" "$ok"
            [ "$ok" = true ] || printf '%s' "${out:-no such process}" | json_text
            printf '"}\n'
            ;;
        esac
        ;;
    esac
  elif [ $? -le 128 ]; then
    exit 0
  fi
done
