# shellcheck shell=bash
# Ctrl + Volume. Keep the player's volume separate from the output device.
case "$1" in
  up)   action=increment; sign=+ ;;
  down) action=decrement; sign=- ;;
  *) exit 2 ;;
esac

# DMS tracks the player selected in the media panel, including a pinned
# player when several are playing. Its mpris commands use that same player.
if player=$(dms ipc call settings dumpSession 2>/dev/null | jq -er '.lastPlayerIdentity // ""'); then
  adjust=(dms ipc call mpris "$action" 5)
else
  # A desktop without DMS can still control a playing MPRIS instance.
  player=
  while read -r status instance; do
    if [[ $status == Playing ]]; then
      player=${instance%%.*}
      adjust=(playerctl --player "$instance" volume "0.05$sign")
      break
    fi
  done < <(playerctl --all-players --format '{{status}} {{playerInstance}}' status 2>/dev/null)
fi

# Firefox omits MPRIS volume and Chromium reports a fixed value. Browser
# identities and process names differ, for example Mozilla Firefox and firefox.
browser='(^|[ ._-])(firefox|chromium|chrome|qutebrowser|brave|vivaldi|zen|msedge|edge)([ ._-]|$)'
if [[ -n $player && ( $player == "MPD on "* || ! ${player,,} =~ $browser ) ]]; then
  exec "${adjust[@]}"
fi

# Some browsers play audio without registering a media player. In that
# case only act if exactly one browser is playing. Never adjust the sink.
pw-dump | jq -r --arg player "$player" --arg pattern "$browser" '
  def browser:
    strings | ascii_downcase | match($pattern).captures[1].string | sub("^msedge$"; "edge");
  [ .[] | select(.info.state == "running")
    | .info.props as $p | select($p["media.class"] == "Stream/Output/Audio")
    | {id, app: first(($p["application.name"], $p["application.process.binary"], $p["node.name"]) | browser)}
  ]
  | (if $player == "" then map(.app) | unique | select(length == 1) | .[0]
     else $player | browser end) as $target
  | .[] | select(.app == $target) | .id | numbers
' | while read -r id; do
  wpctl set-volume -l 1.0 "$id" "5%$sign"
done
