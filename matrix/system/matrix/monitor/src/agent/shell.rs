// shell — the basic agent: a POSIX sh script for the machines that cannot
// run the full one. That is a phone without Nixup (not NixOS), and
// a NixOS host that has not been rebuilt with `matrix monitor` yet.
//
// It is sent over SSH as the input of `sh -s`, so there is nothing to
// install and no quoting to get wrong, and it reports what any Linux
// kernel shows to anyone: CPU, memory, load, uptime, disks, network
// counters, temperature and battery — the same "sys" message the full
// agent sends, with the same field names. Commands (health, security,
// sync) get no answer here; the screen says so.

/// The script, for the device the screen calls `host` (the phone's own
/// hostname is just "localhost").
pub fn script(host: &str) -> String {
    let safe: String = host.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_' || *c == '.').collect();
    format!("MM_HOST='{safe}'\n{SCRIPT}")
}

const SCRIPT: &str = r#"
esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
U=$(id -un 2>/dev/null || echo "?")
K=$(uname -r 2>/dev/null)
if command -v getprop >/dev/null 2>&1; then
  OS="Android $(getprop ro.build.version.release) · $(getprop ro.product.model)"
elif [ -r /etc/os-release ]; then
  OS=$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | tr -d '"')
else
  OS=$(uname -s)
fi
UP=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
NOW=$(date +%s)
BOOT=$(awk -v n="$NOW" -v u="${UP:-0}" 'BEGIN { printf "%d", n - u }')
printf '{"t":"hello","v":1,"host":"%s","agent":"basic","kind":"basic","user":"%s","os":"%s","kernel":"%s","boot":%s}\n' \
  "$MM_HOST" "$(esc "$U")" "$(esc "$OS")" "$(esc "$K")" "$BOOT"

disks_json() {
  # Android: /data, the shared storage (/sdcard) and each SD card, found in
  # /proc/mounts — /storage itself cannot be listed by an app. Its FUSE
  # views all say /dev/fuse, so the same disk is told apart by its size.
  key=1
  command -v getprop >/dev/null 2>&1 && key=2
  if [ "$key" = 2 ]; then
    set -- /data /sdcard
    for m in $(awk '$2 ~ /^\/storage\/[^\/]+$/ && $2 != "/storage/emulated" && $2 != "/storage/self" && $3 != "tmpfs" { print $2 }' /proc/mounts 2>/dev/null | sort -u); do
      set -- "$@" "$m"
    done
    df -P -k "$@" 2>/dev/null
  else
    df -P -k -l -x tmpfs -x devtmpfs -x efivarfs -x overlay -x squashfs -x ramfs 2>/dev/null
  fi | awk -v key="$key" 'NR > 1 && $2 > 0 && !seen[$key]++ {
      gsub(/"/, "", $6)
      printf "%s{\"mount\":\"%s\",\"fs\":\"\",\"total\":%.0f,\"used\":%.0f}", (n++ ? "," : ""), $6, $2 * 1024, $3 * 1024
    }'
}

battery_json() {
  pct=""; status=""; ac=false
  for d in /sys/class/power_supply/*; do
    [ -r "$d/type" ] || continue
    t=$(cat "$d/type" 2>/dev/null)
    case "$t" in
      Battery)
        [ "$(cat "$d/scope" 2>/dev/null)" = "Device" ] && continue
        [ -z "$pct" ] && pct=$(cat "$d/capacity" 2>/dev/null) && status=$(cat "$d/status" 2>/dev/null | tr 'A-Z' 'a-z') ;;
      Mains|USB|USB_C|USB_PD)
        [ "$(cat "$d/online" 2>/dev/null)" = "1" ] && ac=true ;;
    esac
  done
  case "$status" in charging|full) ac=true ;; esac
  if [ -n "$pct" ]; then printf '{"pct":%s,"status":"%s","ac":%s}' "$pct" "$status" "$ac"; else printf null; fi
}

temp_value() {
  max=0
  for z in /sys/class/thermal/thermal_zone*; do
    [ -r "$z/type" ] || continue
    case "$(cat "$z/type" 2>/dev/null)" in
      *cpu*|*tsens*|*soc*|x86_pkg_temp|*CPU*)
        v=$(cat "$z/temp" 2>/dev/null) || continue
        [ -n "$v" ] && [ "$v" -gt "$max" ] 2>/dev/null && max=$v ;;
    esac
  done
  if [ "$max" -gt 0 ] 2>/dev/null; then awk -v m="$max" 'BEGIN { if (m > 1000) m /= 1000; printf "%.1f", m }'; else printf null; fi
}

PREV_CPU=""
PREV_NET=""
PREV_T=""
DISKS="[]"
i=0
while :; do
  T=$(date +%s)
  if [ $((i % 10)) -eq 0 ]; then DISKS="[$(disks_json)]"; fi
  i=$((i + 1))
  DT=0
  [ -n "$PREV_T" ] && DT=$((T - PREV_T))
  OUT=$(awk -v prevcpu="$PREV_CPU" -v prevnet="$PREV_NET" -v dt="$DT" '
    function kind(n) {
      if (n ~ /^tailscale/) return "tailnet"
      if (n ~ /^wl/) return "wifi"
      if (n ~ /^(en|eth)/) return "ethernet"
      if (n ~ /^(proton|wg|tun|ppp)/) return "vpn"
      if (n ~ /^(rmnet|ccmni|wwan|r_rmnet)/) return "mobile"
      if (n ~ /^(docker|virbr|vnet|veth|br-)/) return "virtual"
      return "other"
    }
    FILENAME == "/proc/stat" && $1 ~ /^cpu/ {
      tot = 0; for (k = 2; k <= 9 && k <= NF; k++) tot += $k
      idle = $5 + $6
      cpus[ncpu++] = tot ":" idle
    }
    FILENAME == "/proc/meminfo" { mem[$1] = $2 * 1024 }
    FILENAME == "/proc/loadavg" { l1 = $1; l2 = $2; l3 = $3; split($4, pr, "/"); procs = pr[2] }
    FILENAME == "/proc/uptime" { up = $1 }
    FILENAME == "/proc/net/dev" && FNR > 2 {
      line = $0; sub(/^ */, "", line); split(line, a, ":"); name = a[1]
      split(a[2], f, " ")
      if (name == "lo" || f[1] + f[9] == 0) next
      nets[nn++] = name; rx[name] = f[1]; tx[name] = f[9]
    }
    END {
      np = split(prevcpu, pc, " ")
      cpu = "null"; cores = ""
      for (k = 0; k < ncpu; k++) {
        split(cpus[k], c, ":")
        state = state (k ? " " : "") cpus[k]
        if (np == ncpu) {
          split(pc[k + 1], p, ":")
          d = c[1] - p[1]; di = c[2] - p[2]
          v = (d > 0) ? (d - di) * 100 / d : 0
          if (k == 0) cpu = sprintf("%.1f", v)
          else cores = cores (cores != "" ? "," : "") sprintf("%.1f", v)
        }
      }
      nprev = split(prevnet, pn, " ")
      for (k = 1; k <= nprev; k++) { split(pn[k], q, ":"); prx[q[1]] = q[2]; ptx[q[1]] = q[3] }
      ifs = ""; netstate = ""
      for (k = 0; k < nn; k++) {
        n = nets[k]
        rbps = 0; tbps = 0
        if (dt > 0 && (n in prx)) { rbps = (rx[n] - prx[n]) / dt; tbps = (tx[n] - ptx[n]) / dt }
        if (rbps < 0) rbps = 0; if (tbps < 0) tbps = 0
        ifs = ifs (k ? "," : "") sprintf("{\"name\":\"%s\",\"kind\":\"%s\",\"rx\":%.0f,\"tx\":%.0f,\"rx_bps\":%.1f,\"tx_bps\":%.1f}", n, kind(n), rx[n], tx[n], rbps, tbps)
        netstate = netstate (k ? " " : "") n ":" rx[n] ":" tx[n]
      }
      mt = mem["MemTotal:"]; ma = mem["MemAvailable:"]
      st = mem["SwapTotal:"]; sf = mem["SwapFree:"]
      printf "{\"t\":\"sys\",\"uptime\":%s,\"load\":[%s,%s,%s],\"ncpu\":%d,\"cpu\":%s,\"cores\":[%s],\"mem_total\":%.0f,\"mem_used\":%.0f,\"swap_total\":%.0f,\"swap_used\":%.0f,\"nets\":[%s],\"procs\":%d,\"disks\":DISKS_HERE,\"temp\":TEMP_HERE,\"battery\":BATTERY_HERE}\n", \
        (up == "" ? 0 : up), (l1 == "" ? 0 : l1), (l2 == "" ? 0 : l2), (l3 == "" ? 0 : l3), ncpu - 1, cpu, cores, mt, mt - ma, st, st - sf, ifs, procs
      print state
      print netstate
    }' /proc/stat /proc/meminfo /proc/loadavg /proc/uptime /proc/net/dev 2>/dev/null)
  LINE=$(printf '%s\n' "$OUT" | sed -n 1p)
  PREV_CPU=$(printf '%s\n' "$OUT" | sed -n 2p)
  PREV_NET=$(printf '%s\n' "$OUT" | sed -n 3p)
  PREV_T=$T
  BAT=$(battery_json)
  TEMP=$(temp_value)
  LINE=$(printf '%s' "$LINE" | sed "s|DISKS_HERE|$DISKS|; s|TEMP_HERE|$TEMP|; s|BATTERY_HERE|$BAT|")
  printf '%s\n' "$LINE" | sed "s|^{\"t\":\"sys\",|{\"t\":\"sys\",\"ts\":$T,|" || exit 0
  sleep 2
done
"#;
