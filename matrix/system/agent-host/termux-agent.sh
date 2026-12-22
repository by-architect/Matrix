#!/data/data/com.termux/files/usr/bin/bash
# termux-agent — matrix-agent-host for the phone (Termux, not NixOS).
#
# How it works:
#   1. scripts/logos-setup.sh copies this to ~/.matrix-agent/matrix-agent-host
#      on the phone, and puts the agent's SSH key in ~/.ssh/authorized_keys
#      with command="…/matrix-agent-host": that key can start this, and only
#      this.
#   2. The request arrives in SSH_ORIGINAL_COMMAND, never through a shell:
#      "<action> <base64 JSON arguments>", the same as on the NixOS hosts
#      (matrix/system/agent-host/matrix_agent_host.py).
#   3. Actions: info (battery, network, storage…), files (list, find, read…)
#      and phone (calls, text messages, contacts, location). Each answers
#      one JSON object: {"ok":true,"text":…} or {"ok":false,"error":…}.
#   4. Needs jq and the termux-api package, plus the Termux:API app;
#      logos-setup.sh installs the first two.
set -u

AGENT_DIR="$HOME/.matrix-agent"
# Contents never read out, however the path is written.
DENY_READ=('*/.ssh/*' '*/.gnupg/*' '*/secrets/*' '*.key' '*.pem' '*/.matrix-agent/*'
  '*/.password-store/*' '*.kdbx')

answer_ok() {
  jq -cn --arg text "$1" '{ok: true, text: $text}'
  exit 0
}

answer_err() {
  jq -cn --arg error "$1" '{ok: false, error: $error}'
  exit 1
}

command -v jq >/dev/null 2>&1 || {
  printf '%s\n' '{"ok":false,"error":"jq is missing on the phone; run scripts/logos-setup.sh again"}'
  exit 1
}

REQUEST="${SSH_ORIGINAL_COMMAND:-}"
[ -n "$REQUEST" ] || answer_err "no request; this only answers the agent's SSH key"
ACTION="${REQUEST%% *}"
ENCODED="${REQUEST#* }"
[ "$ACTION" != "$REQUEST" ] || answer_err "expected: <action> <base64 JSON>"
ARGS="$(printf '%s' "$ENCODED" | base64 -d 2>/dev/null)" || answer_err "the arguments are not base64"
jq -e 'type == "object"' >/dev/null 2>&1 <<< "$ARGS" || answer_err "the arguments must be a JSON object"

arg() {
  jq -r --arg key "$1" '.[$key] // empty | tostring' <<< "$ARGS"
}

limit_arg() {
  local value
  value="$(arg limit)"
  case "$value" in
    '' | *[!0-9]*) printf '%s' "${1:-20}" ;;
    *) if [ "$value" -gt 300 ]; then printf 300; else printf '%s' "$value"; fi ;;
  esac
}

# termux-api asks the Android app, which can hang when it is missing or a
# permission dialog is waiting: never longer than this.
api() {
  timeout 25 "$@" 2>/dev/null
}

need_api() {
  command -v "$1" >/dev/null 2>&1 || answer_err "$1 is missing: install the termux-api package and the Termux:API app"
}

read_denied() {
  local pattern
  for pattern in "${DENY_READ[@]}"; do
    # shellcheck disable=SC2053 # the right side is a pattern on purpose
    [[ $1 == $pattern ]] && return 0
  done
  return 1
}

expand_path() {
  local path="${1:-$2}"
  # shellcheck disable=SC2088 # matching a literal "~/" the agent sent
  case "$path" in
    '~') path="$HOME" ;;
    '~/'*) path="$HOME/${path#\~/}" ;;
    /*) ;;
    *) path="$HOME/$path" ;;
  esac
  printf '%s' "$path"
}


# --- info ---------------------------------------------------------------------

# These print a line or two of text, never the JSON answer: they also run
# inside $( ) for the summary, where an exit would only leave that subshell.
info_battery() {
  local out
  out="$(api termux-battery-status)"
  if [ -z "$out" ]; then
    printf 'Battery: no answer from Termux:API (is the app installed?)\n'
    return
  fi
  jq -r '"Battery \(.percentage)% \(.status | ascii_downcase), \(.plugged | ascii_downcase | sub("plugged_"; "plugged into ")), \(.temperature | floor)°C, health \(.health | ascii_downcase)"' <<< "$out"
}

info_network() {
  local out
  out="$(api termux-wifi-connectioninfo)"
  if [ -z "$out" ]; then
    printf 'Wi-Fi: no answer from Termux:API\n'
  else
    jq -r '
      if (.supplicant_state // "") == "COMPLETED"
      then "Wi-Fi: \(.ssid) (\(.rssi) dBm, \(.link_speed_mbps) Mbps), address \(.ip)"
      else "Not on Wi-Fi (mobile data or offline)" end' <<< "$out"
  fi
  ip -4 -br address 2>/dev/null | awk '$1 != "lo" { print "Address: " $0 }'
}

info_public_ip() {
  local out
  out="$(curl -fsS --max-time 12 https://ipinfo.io/json 2>/dev/null)"
  if [ -z "$out" ]; then
    printf 'Cannot reach ipinfo.io from the phone\n'
    return
  fi
  jq -r '"Public address \(.ip): \(.city), \(.region), \(.country); network \(.org)"' <<< "$out"
}

info_internet() {
  local url out rows="" failed=0
  for url in https://www.google.com/generate_204 https://1.1.1.1/cdn-cgi/trace; do
    if out="$(curl -o /dev/null -sS --max-time 10 -w '%{http_code} %{time_total}' "$url" 2>&1)"; then
      rows="$rows${rows:+$'\n'}HTTP ${url#https://}: $out s"
    else
      rows="$rows${rows:+$'\n'}HTTP ${url#https://}: FAILED"
      failed=$((failed + 1))
    fi
  done
  if [ "$failed" -eq 0 ]; then printf 'Internet works on the phone.\n%s\n' "$rows"
  elif [ "$failed" -eq 2 ]; then printf 'No internet on the phone.\n%s\n' "$rows"
  else printf 'Internet partly works on the phone.\n%s\n' "$rows"; fi
}

info_uptime() {
  awk '{ s = int($1); printf "Up %dd %dh %dm\n", s / 86400, (s % 86400) / 3600, (s % 3600) / 60 }' /proc/uptime 2>/dev/null \
    || uptime
}

info_disks() {
  df -h "$HOME" /storage/emulated/0 /storage/* 2>/dev/null | awk '!seen[$0]++'
}

info_memory() {
  awk '/^MemTotal/ { t = $2 } /^MemAvailable/ { a = $2 } END { printf "Memory: %.1f GB used of %.1f GB\n", (t - a) / 1048576, t / 1048576 }' /proc/meminfo 2>/dev/null \
    || printf 'Memory information is not readable\n'
}

action_info() {
  local what
  what="$(arg what)"
  case "${what:-summary}" in
    summary)
      need_api termux-battery-status
      answer_ok "$(printf 'logos (phone)\n%s\n%s\n%s\n%s' "$(info_uptime)" "$(info_battery)" "$(info_network)" "$(info_memory)")" ;;
    battery | temperature) need_api termux-battery-status; answer_ok "$(info_battery)" ;;
    network) need_api termux-wifi-connectioninfo; answer_ok "$(info_network)" ;;
    public_ip) answer_ok "$(info_public_ip)" ;;
    internet) answer_ok "$(info_internet)" ;;
    uptime) answer_ok "$(info_uptime)" ;;
    disks) answer_ok "$(info_disks)" ;;
    memory) answer_ok "$(info_memory)" ;;
    *) answer_err "$what is not available on the phone (Android keeps it from apps)" ;;
  esac
}

# --- files --------------------------------------------------------------------

action_files() {
  local op path pattern limit
  op="$(arg op)"
  limit="$(limit_arg 40)"
  if [ "${op:-list}" = recent ]; then
    path="$(expand_path "$(arg path)" /storage/emulated/0/Download)"
  else
    path="$(expand_path "$(arg path)" '~')"
  fi
  case "${op:-list}" in
    list)
      [ -d "$path" ] || answer_err "$path is not a folder"
      answer_ok "$(printf '%s:\n' "$path"; find "$path" -mindepth 1 -maxdepth 1 -printf '%y\t%f\t%s\t%TY-%Tm-%Td %TH:%TM\n' 2>/dev/null \
        | sort -t "$(printf '\t')" -k1,1 -k2,2f | head -n "$limit" \
        | awk -F '\t' '{ if ($1 == "d") print $2 "/  (folder, " $4 ")"; else print $2 "  (" $3 " bytes, " $4 ")" }')" ;;
    find)
      pattern="$(arg pattern)"
      [ -n "$pattern" ] || answer_err "pattern is required"
      case "$pattern" in *'*'* | *'?'* | *'['*) ;; *) pattern="*$pattern*" ;; esac
      answer_ok "$(printf 'Matches for %s under %s:\n' "$pattern" "$path"; timeout 40 find "$path" -iname "$pattern" 2>/dev/null | head -n "$limit")" ;;
    info)
      [ -e "$path" ] || answer_err "$path does not exist"
      answer_ok "$(stat -c $'%n\nsize %s bytes, modified %y' "$path" 2>/dev/null)" ;;
    read)
      if read_denied "$path"; then answer_err "$path holds keys or secrets; its contents are never read out"; fi
      [ -f "$path" ] || answer_err "$path is not a file"
      if [ "$(head -c 8000 "$path" | tr -d '\000' | wc -c)" -ne "$(head -c 8000 "$path" | wc -c)" ]; then
        answer_err "$path is not a text file"
      fi
      answer_ok "$(printf '%s:\n' "$path"; head -c 12000 "$path")" ;;
    recent)
      [ -d "$path" ] || answer_err "$path is not a folder"
      answer_ok "$(printf 'Newest files in %s:\n' "$path"; find "$path" -maxdepth 3 -type f -printf '%T@\t%TY-%Tm-%Td %TH:%TM\t%p\t%s\n' 2>/dev/null \
        | sort -rn | head -n "$limit" | awk -F '\t' '{ print $2 "  " $3 "  (" $4 " bytes)" }')" ;;
    usage)
      [ -d "$path" ] || answer_err "$path is not a folder"
      answer_ok "$(printf 'Space used under %s:\n' "$path"; timeout 60 du -xh --max-depth=1 "$path" 2>/dev/null | sort -rh | head -n "$limit")" ;;
    *) answer_err "$op is not available on the phone" ;;
  esac
}

# --- phone --------------------------------------------------------------------

action_phone() {
  local op limit search number text out
  op="$(arg op)"
  limit="$(limit_arg 10)"
  search="$(arg search)"
  case "$op" in
    calls)
      need_api termux-call-log
      out="$(api termux-call-log -l 200)" || answer_err "termux-call-log gave no answer (allow Phone and Call log for Termux:API)"
      answer_ok "$(jq -r --arg s "$search" --argjson n "$limit" '
        [ .[] | select($s == "" or ((.name // "") + " " + (.phone_number // "") | ascii_downcase | contains($s | ascii_downcase))) ]
        | sort_by(.date) | reverse | .[:$n][]
        | "\(.date)  \(.type | ascii_downcase)  \(.name // "unknown") \(.phone_number)  \(.duration)"' <<< "$out")" ;;
    sms)
      need_api termux-sms-list
      out="$(api termux-sms-list -l 200 -t all)" || answer_err "termux-sms-list gave no answer (allow SMS for Termux:API)"
      answer_ok "$(jq -r --arg s "$search" --argjson n "$limit" '
        [ .[] | select($s == "" or (((.number // "") + " " + (.sender // "") + " " + (.body // "")) | ascii_downcase | contains($s | ascii_downcase))) ]
        | sort_by(.received) | reverse | .[:$n][]
        | "\(.received)  \(.type)  \(.sender // .number): \((.body // "") | gsub("\n"; " ") | .[:200])"' <<< "$out")" ;;
    send_sms)
      need_api termux-sms-send
      number="$(arg number)"
      text="$(arg text)"
      case "$number" in
        '' | *[!0-9+\ -]*) answer_err "number must be a phone number (digits, +, spaces)" ;;
      esac
      [ -n "$text" ] || answer_err "text is required"
      api termux-sms-send -n "${number// /}" "$text" || answer_err "the phone did not send it"
      answer_ok "Sent to $number: $text" ;;
    contacts)
      need_api termux-contact-list
      out="$(api termux-contact-list)" || answer_err "termux-contact-list gave no answer (allow Contacts for Termux:API)"
      answer_ok "$(jq -r --arg s "$search" --argjson n "$limit" '
        [ .[] | select($s == "" or (((.name // "") + " " + (.number // "")) | ascii_downcase | contains($s | ascii_downcase))) ]
        | .[:$n][] | "\(.name): \(.number)"' <<< "$out")" ;;
    battery) need_api termux-battery-status; answer_ok "$(info_battery)" ;;
    wifi) need_api termux-wifi-connectioninfo; answer_ok "$(info_network)" ;;
    location)
      need_api termux-location
      out="$(timeout 40 termux-location -p network -r once 2>/dev/null)" || answer_err "no location (allow Location for Termux:API, and turn location on)"
      answer_ok "$(jq -r '"Phone is near \(.latitude), \(.longitude) (±\(.accuracy | floor) m, from \(.provider))"' <<< "$out")" ;;
    *) answer_err "unknown phone op: $op" ;;
  esac
}

mkdir -p "$AGENT_DIR"
case "$ACTION" in
  info) action_info ;;
  files) action_files ;;
  phone) action_phone ;;
  *) answer_err "no action called $ACTION on the phone" ;;
esac
