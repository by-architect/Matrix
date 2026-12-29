#!/usr/bin/env bash
# Exercise Ctrl + Volume without a desktop, sound devices or phone.
set -euo pipefail
script=${1:-"$(dirname "$0")/../modules/home-manager/desktop/main/hyprland/player-volume.sh"}
bin=$(mktemp -d)
trap 'rm -rf "$bin"' EXIT
export PATH="$bin:$PATH"

cat > "$bin/dms" <<'SH'
#!/bin/sh
if [ "$*" = "ipc call settings dumpSession" ]; then
  [ -n "$PLAYER" ] || exit 1
  jq -n --arg player "$PLAYER" '{lastPlayerIdentity: $player}'
else
  echo "dms $*"
fi
SH
cat > "$bin/playerctl" <<'SH'
#!/bin/sh
if [ "$1" = --all-players ]; then
  printf '%s\n' "$PLAYERS"
else
  echo "playerctl $*"
fi
SH
cat > "$bin/pw-dump" <<'SH'
#!/bin/sh
if [ -n "$STREAMS" ]; then echo "$STREAMS"; exit; fi
cat <<'JSON'
[
  {"id":1,"info":{"state":"running","props":{"media.class":"Audio/Sink","node.name":"Firefox"}}},
  {"id":2,"info":{"state":"idle","props":{"media.class":"Stream/Output/Audio","application.name":"Firefox"}}},
  {"id":3,"info":{"state":"running","props":{"media.class":"Stream/Output/Audio","application.name":"Firefox"}}},
  {"id":4,"info":{"state":"running","props":{"media.class":"Stream/Output/Audio","application.process.binary":"google-chrome"}}},
  {"id":5,"info":{"state":"running","props":{"media.class":"Stream/Output/Audio","application.name":"Zen Browser"}}}
]
JSON
SH
printf '%s\n' '#!/bin/sh' 'echo "wpctl $*"' > "$bin/wpctl"
chmod +x "$bin"/*

check() {
  local result
  result=$(PLAYER="$1" bash -euo pipefail "$script" "$2")
  if [[ $result != "$3" ]]; then
    echo "For $1 $2 expected '$3', got '$result'." >&2
    exit 1
  fi
}

check "MPD on zen.example.invalid:6600" up "dms ipc call mpris increment 5"
check "VLC media player" down "dms ipc call mpris decrement 5"
check "Mozilla Firefox" up "wpctl set-volume -l 1.0 3 5%+"
check "Google Chrome" down "wpctl set-volume -l 1.0 4 5%-"
check "Zen OSS Team zen" up "wpctl set-volume -l 1.0 5 5%+"
check "Chromium" up ""
PLAYERS=$'Paused vlc\nPlaying mpd.instance42\nPlaying firefox.instance3' check "" down "playerctl --player mpd.instance42 volume 0.05-"
PLAYERS="Paused vlc" check "" up ""
STREAMS='[{"id":6,"info":{"state":"running","props":{"media.class":"Stream/Output/Audio","node.name":"qutebrowser"}}}]' \
  check "" down "wpctl set-volume -l 1.0 6 5%-"
STREAMS='[]' check "" up ""
