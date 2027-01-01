# shellcheck shell=bash
# voice-android.sh — `matrix voice` on a phone: what its Snapcast app plays, and making it play another machine;
# where its MPD plays.
#
# How it works:
#   1. A phone runs no matrix, so `matrix voice` sends this over SSH (`ssh <phone> bash -s`), as the SSH user
#      (Termux's), with VOICE_ACTION and VOICE_ADDRESS, VOICE_PORT, VOICE_SINCE, VOICE_PHONE, VOICE_SEND,
#      VOICE_MPD_PORT in front. It prints key=value lines, which matrix reads.
#   2. The phone plays sound through the Snapcast app (de.badaix.snapcast). Its player service takes the machine
#      to play with each start (EXTRA_HOST, EXTRA_PORT), so `am` starts it on any machine's address and stops
#      it; as root (su), which Android lets start an app's service from the background.
#   3. What it plays now is the running snapclient's own command line (-h <address> -p <port>), read as root:
#      another app's processes are hidden from the SSH user.
#   4. Two files in the SSH user's home keep what a pause stopped: voice-speaker-paused (the address the app
#      played, to play it again) and voice-players-paused (MPD, which matrix pauses from the PC).
#   5. MPD with output "phone" (modules/android/services/mpd) plays the phone's own music itself, on its output
#      "Phone", and sends it to other machines on its output "Snapcast". `outputs` turns each on or off over
#      MPD's own protocol (127.0.0.1, VOICE_MPD_PORT); own_output and send_output report them (1 or 0), and
#      are missing when MPD has no such output (another output type, or MPD not running).
#
# Actions: state · listen (VOICE_ADDRESS, VOICE_PORT) · stop · speaker-pause · speaker-resume
#          players-paused (VOICE_SINCE) · players-resumed
#          outputs (VOICE_PHONE, VOICE_SEND: on or off; the app stops too)
# By hand:  { echo VOICE_ACTION=state; cat voice-android.sh; } | ssh logos bash -s

VOICE_ACTION="${VOICE_ACTION:-state}"
VOICE_ADDRESS="${VOICE_ADDRESS:-}"
VOICE_PORT="${VOICE_PORT:-1704}"
VOICE_SINCE="${VOICE_SINCE:-}"
VOICE_PHONE="${VOICE_PHONE:-on}"
VOICE_SEND="${VOICE_SEND:-off}"
VOICE_MPD_PORT="${VOICE_MPD_PORT:-6600}"

STATE_DIR="$HOME/.local/state/matrix"
SPEAKER_PAUSED="$STATE_DIR/voice-speaker-paused"
PLAYERS_PAUSED="$STATE_DIR/voice-players-paused"

# The root half: runs under su in Android's own sh (mksh), so it keeps to plain sh. It does the action, then
# reports: was_host/was_port (what played before it), app, playing, host, port, own_output, send_output, ips.
root_part() {
  action="$1"
  address="$2"
  port="$3"
  phone="$4"
  send="$5"
  mpd_port="$6"
  service=de.badaix.snapcast/.SnapclientService

  # One command to MPD; its answer.
  mpd_say() { printf '%s\nclose\n' "$1" | timeout 5 toybox nc 127.0.0.1 "$mpd_port" 2> /dev/null; }
  # "<id> <1|0>" of MPD's output named $1 (1: on); nothing when it has none.
  mpd_output() {
    [ "$mpd_port" != 0 ] || return 0
    mpd_say outputs | while IFS= read -r line; do
      case "$line" in
        "outputid: "*) id="${line#outputid: }" ;;
        "outputname: "*) name="${line#outputname: }" ;;
        "outputenabled: "*) [ "$name" = "$1" ] && echo "$id ${line#outputenabled: }" ;;
      esac
    done
  }
  # Turns MPD's output named $1 on or off ($2), unless it is already.
  set_output() {
    out="$(mpd_output "$1")"
    [ -n "$out" ] || return 0
    case "$2:${out#* }" in
      on:0) mpd_say "enableoutput ${out% *}" > /dev/null ;;
      off:1) mpd_say "disableoutput ${out% *}" > /dev/null ;;
    esac
  }

  # The player's snapclient: a process of its own, libsnapclient.so, with the address in its arguments.
  player_pid() { pgrep -f libsnapclient.so 2> /dev/null | head -n 1; }
  # Prints host=… and port=… from that process's arguments; $1 goes in front of each key.
  player_target() {
    pid="$(player_pid)"
    [ -n "$pid" ] || return 0
    # shellcheck disable=SC2046  # the arguments, split on purpose
    set -- $(tr '\000' ' ' < "/proc/$pid/cmdline")
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -h) echo "$prefix""host=$2"; shift ;;
        -p) echo "$prefix""port=$2"; shift ;;
      esac
      shift
    done
  }
  # Up to five seconds for the player to be running (yes) or gone (no).
  wait_player() {
    i=0
    while [ "$i" -lt 20 ]; do
      if [ -n "$(player_pid)" ]; then [ "$1" = yes ] && return 0; else [ "$1" = no ] && return 0; fi
      sleep 0.25
      i=$((i + 1))
    done
    return 1
  }
  # Always asked, even with no player running: the app ignores a start while it believes it plays, and that
  # belief can outlive a player that died. A stop it cannot take (the app asleep, nothing to stop) is no harm.
  stop_player() {
    am startservice -n "$service" -a ACTION_STOP > /dev/null 2>&1
    wait_player no
  }

  prefix=was_
  player_target
  prefix=

  case "$action" in
    listen)
      stop_player
      am start-foreground-service -n "$service" -a ACTION_START \
        --es EXTRA_HOST "$address" --ei EXTRA_PORT "$port" > /dev/null 2>&1
      wait_player yes || echo "error=the Snapcast app did not start its player"
      ;;
    stop)
      stop_player || echo "error=the Snapcast app's player did not stop"
      ;;
    outputs)
      stop_player || echo "error=the Snapcast app's player did not stop"
      if [ -z "$(mpd_output Phone)" ]; then
        echo "error=MPD has no Phone output, or is not running (port $mpd_port)"
      else
        set_output Phone "$phone"
        set_output Snapcast "$send"
      fi
      ;;
  esac

  if pm path de.badaix.snapcast > /dev/null 2>&1; then echo app=yes; else echo app=no; fi
  if [ -n "$(player_pid)" ]; then echo playing=yes; else echo playing=no; fi
  player_target
  out="$(mpd_output Phone)"
  [ -n "$out" ] && echo "own_output=${out#* }"
  out="$(mpd_output Snapcast)"
  [ -n "$out" ] && echo "send_output=${out#* }"
  ips=""
  # "2: wlan0    inet 192.168.43.1/24 brd …": the fourth word.
  while read -r _ _ _ ip _; do ips="$ips $ip"; done <<EOF
$(ip -o -4 addr show 2> /dev/null)
EOF
  echo "ips=${ips# }"
}

# Runs root_part as root, with this action. Its source goes as text: su's sh reads it from stdin.
as_root() {
  {
    declare -f root_part
    printf 'root_part %q %q %q %q %q %q\n' "$1" "${2:-}" "${3:-}" "$VOICE_PHONE" "$VOICE_SEND" "$VOICE_MPD_PORT"
  } | su -c "sh -s" 2>&1 || echo "error=su ended with $?"
}

main() {
  local out was_host was_port address port
  if ! command -v su > /dev/null 2>&1; then
    echo "error=no su on PATH"
    return 0
  fi
  mkdir -p "$STATE_DIR"
  case "$VOICE_ACTION" in
    state)
      as_root state
      ;;
    listen)
      rm -f "$SPEAKER_PAUSED"
      as_root listen "$VOICE_ADDRESS" "$VOICE_PORT"
      ;;
    stop | outputs)
      rm -f "$SPEAKER_PAUSED"
      as_root "$VOICE_ACTION"
      ;;
    speaker-pause)
      out="$(as_root stop)"
      was_host="$(sed -n 's/^was_host=//p' <<< "$out")"
      was_port="$(sed -n 's/^was_port=//p' <<< "$out")"
      # Only what was playing is kept: a pause of a player that was not playing has nothing to resume.
      if [ -n "$was_host" ] && [ ! -e "$SPEAKER_PAUSED" ]; then
        printf '%s %s %s\n' "$was_host" "${was_port:-1704}" "$VOICE_SINCE" > "$SPEAKER_PAUSED"
      fi
      printf '%s\n' "$out"
      ;;
    speaker-resume)
      if [ -e "$SPEAKER_PAUSED" ]; then
        read -r address port _ < "$SPEAKER_PAUSED" || true
        rm -f "$SPEAKER_PAUSED"
        as_root listen "$address" "${port:-1704}"
      else
        as_root state
      fi
      ;;
    players-paused)
      [ -e "$PLAYERS_PAUSED" ] || printf '%s\n' "$VOICE_SINCE" > "$PLAYERS_PAUSED"
      as_root state
      ;;
    players-resumed)
      rm -f "$PLAYERS_PAUSED"
      as_root state
      ;;
    *)
      echo "error=unknown action: $VOICE_ACTION"
      ;;
  esac
  if [ -e "$SPEAKER_PAUSED" ]; then echo "speaker_paused=$(cat "$SPEAKER_PAUSED")"; fi
  if [ "$VOICE_MPD_PORT" != 0 ] && [ -e "$PLAYERS_PAUSED" ]; then echo "players_paused=$(cat "$PLAYERS_PAUSED")"; fi
}

# The script itself comes in on stdin: everything runs from inside main, read whole before it starts, so no
# command in it can read the rest as its input.
main < /dev/null
