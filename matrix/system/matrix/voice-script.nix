# voice-script — `matrix voice`: which machine's sound plays where (./default.nix puts it before
# matrix-script.nix).
#
# How it works:
#   1. A computer with the snapcast module sends its sound (snapserver, port 1704) and plays another
#      machine's (matrix-snapclient, a user unit). The phone plays its MPD music itself (MPD's output
#      "Phone"), sends it with MPD's own Snapcast output (port 1704, through Seraph's Tailscale), and
#      plays other machines' sound through its Snapcast app. With MPD's output type "snapcast" the app
#      plays its music too, from 127.0.0.1.
#   2. `matrix voice <from> to <host>…` makes those machines play <from>'s sound, and <from> stop playing
#      it itself: a computer's default output becomes its speakerless "matrix-voice" sink, the phone's
#      MPD turns Phone off and Snapcast on (or its app stops). One route at a time: what an earlier one
#      changed goes back first.
#   3. Each computer is asked and changed through its own matrix (`matrix voice self …`: this one
#      directly, the others over SSH), and keeps its part in ~/.local/state/matrix/voice, so it lasts
#      through restarts. The phone is asked through voice-android.sh, sent over SSH each time.
#   4. `pause` pauses the players where the sound comes from (MPRIS players through playerctl; the
#      phone's MPD through mpc) and stops the machines playing it; `resume` starts those again, then
#      the players, which go on where they were.
# Returns the script text.
{ ... }:

''
  # --- voice ------------------------------------------------------------------

  # Every machine, by name: its tailnet address, SSH port and user, and its
  # kind (nixos, or android for a phone); VOICE_HOSTS in order, this one first.
  # VOICE_REACHES: the machines it may reach, comma-separated (its
  # matrix.machine.access).
  declare -A VOICE_IP=() VOICE_SSHPORT=() VOICE_USER=() VOICE_KIND=() VOICE_REACHES=()
  declare -A VOICE_NO_MPD=()
  # Each machine's answer (JSON, see voice_self_json), and what this run did
  # there.
  declare -A VOICE_STATE=() VOICE_DIDS=()
  VOICE_HOSTS=()
  VOICE_DID=""

  # This machine's part, baked in by default.nix: whether it has the snapcast
  # module, its port, its speakerless sink, its local networks, the players a
  # pause leaves alone. One value, or one line per item of a list.
  voice_conf() {
    jq -r --arg k "$1" '.[$k] | if type == "array" then .[] elif . == null then empty else tostring end' "$VOICE_JSON"
  }

  voice_init() {
    local host ip port user system reaches
    VOICE_ENABLED="$(voice_conf enabled)"
    VOICE_PORT="$(voice_conf port)"
    VOICE_SINK="$(voice_conf sink)"
    VOICE_UNIT="$(voice_conf unit)"
    VOICE_PHONE_PORT="$(voice_conf phonePort)"
    VOICE_MPD_PORT="$(voice_conf mpdPort)"
    while IFS= read -r host; do
      [ -z "$host" ] || VOICE_NO_MPD[$host]=1
    done < <(voice_conf withoutMpd)
    VOICE_STATE_DIR="$HOME/$(voice_conf dir)"
    while IFS=$'\t' read -r host ip port user system reaches; do
      [ -n "$host" ] || continue
      VOICE_IP[$host]="$ip"
      VOICE_SSHPORT[$host]="$port"
      VOICE_USER[$host]="$user"
      VOICE_REACHES[$host]=",$reaches,"
      if [ "$system" = android ]; then VOICE_KIND[$host]=android; else VOICE_KIND[$host]=nixos; fi
      VOICE_HOSTS+=("$host")
    done < <(jq -r --arg here "$CURRENT_HOST" \
      'sort_by(if .hostName == $here then "" else .hostName end) | .[]
        | [.hostName, .ssh.ip, (.ssh.port | tostring), .userName, .system, ((.reaches // []) | join(","))] | @tsv' "$DEVICES_JSON" 2>/dev/null || true)
  }

  # --- this machine's part (matrix voice self) ---------------------------------

  # The user's session as a unit has it: an SSH command may lack these, and
  # systemctl --user, PipeWire and playerctl all need them.
  voice_session_env() {
    XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    DBUS_SESSION_BUS_ADDRESS="''${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
    export XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
  }

  # One key of a state file: voice_value <file> <key>.
  voice_value() { sed -n "s/^$2=//p" "$VOICE_STATE_DIR/$1" 2>/dev/null | head -n 1 || true; }

  # When, and from which machine, for the state files.
  voice_since() { printf '%s from %s' "$(date -Iseconds)" "''${MATRIX_VOICE_FROM:-$CURRENT_HOST}"; }

  voice_did() { if [ -n "$VOICE_DID" ]; then VOICE_DID="$VOICE_DID; $1"; else VOICE_DID="$1"; fi; }

  # The default output as chosen, the way PipeWire keeps it: {"name":"…"}, or
  # nothing when none was chosen (PipeWire then picks the best one itself).
  voice_chosen_sink() {
    pw-metadata -n default 0 default.configured.audio.sink 2>/dev/null \
      | sed -n "s/^update: id:0 key:'default.configured.audio.sink' value:'\(.*\)' type:.*/\1/p" \
      | head -n 1 || true
  }

  voice_sink_name() { jq -r '.name? // empty' <<< "$1" 2>/dev/null || true; }

  # The outputs chosen before, newest first, from WirePlumber's state file.
  # Choosing one puts it on top of that list, and when the chosen one is
  # missing (a headset off) the newest one present wins; so matrix-voice
  # must never stay on it. Read before it is chosen, put back after.
  voice_chosen_sinks() {
    local file="''${XDG_STATE_HOME:-$HOME/.local/state}/wireplumber/default-nodes" name i=0
    [ -r "$file" ] || return 0
    name="$(sed -n 's/^default\.configured\.audio\.sink=//p' "$file" | head -n 1 || true)"
    while [ -n "$name" ]; do
      if [ "$name" != "$VOICE_SINK" ]; then printf '%s\n' "$name"; fi
      name="$(sed -n "s/^default\.configured\.audio\.sink\.$i=//p" "$file" | head -n 1 || true)"
      i=$((i + 1))
    done
  }

  # Chooses the default output ({"name":"…"}), or forgets the choice when
  # given nothing. WirePlumber moves every stream that follows the default.
  voice_choose_sink() {
    if [ -n "$1" ]; then
      pw-metadata -n default 0 default.configured.audio.sink "$1" Spa:String:JSON >/dev/null 2>&1
    else
      pw-metadata -n default -d 0 default.configured.audio.sink >/dev/null 2>&1
    fi
  }

  voice_sink_exists() {
    pw-dump 2>/dev/null | jq -e --arg n "$VOICE_SINK" 'any(.[]; .info.props["node.name"]? == $n)' >/dev/null 2>&1
  }

  # The speakerless sink comes from PipeWire's config (the snapcast module)
  # when PipeWire starts; one that started before that rebuild has none, so
  # it is made here, the same, for as long as that PipeWire runs.
  voice_ensure_sink() {
    local i
    if voice_sink_exists; then return 0; fi
    pw-cli create-node adapter "{ factory.name=support.null-audio-sink node.name=$VOICE_SINK
      node.description=\"Another machine (matrix voice)\" media.class=Audio/Sink audio.position=[ FL FR ]
      monitor.channel-volumes=true priority.session=1 priority.driver=1 object.linger=true }" >/dev/null 2>&1 || true
    for i in 1 2 3 4 5 6 7 8 9 10; do
      if voice_sink_exists; then return 0; fi
      sleep 0.2
    done
    return 1
  }

  # The MPRIS players here a pause may stop: all but the ignored ones.
  voice_players() {
    local player ignored skip
    while IFS= read -r player; do
      [ -n "$player" ] || continue
      skip=0
      while IFS= read -r ignored; do
        case "$player" in "$ignored" | "$ignored".*) skip=1 ;; esac
      done < <(voice_conf ignorePlayers)
      if [ "$skip" = 0 ]; then printf '%s\n' "$player"; fi
    done < <(playerctl -l 2>/dev/null || true)
  }

  # This machine's addresses ("ip/prefix") on the local networks its
  # snapserver answers on too (services.snapcast.localNetworks), while
  # connected to one: a phone there plays from that address, not through
  # Tailscale.
  voice_local_addresses() {
    local line card rest state name network ip
    command -v nmcli >/dev/null 2>&1 || return 0
    [ -n "$(voice_conf localNetworks)" ] || return 0
    # DEVICE:STATE:CONNECTION; a ':' inside a name comes escaped as '\:'.
    while IFS= read -r line; do
      card="''${line%%:*}"
      rest="''${line#*:}"
      state="''${rest%%:*}"
      name="$(printf '%s' "''${rest#*:}" | sed 's/\\\(.\)/\1/g')"
      [[ $state == connected* ]] || continue
      while IFS= read -r network; do
        [ "$name" = "$network" ] || continue
        while read -r _ _ _ ip _; do
          if [ -n "$ip" ]; then printf '%s\n' "$ip"; fi
        done < <(ip -o -4 addr show dev "$card" 2>/dev/null || true)
      done < <(voice_conf localNetworks)
    done < <(timeout 5 nmcli -t -f DEVICE,STATE,CONNECTION device 2>/dev/null || true)
  }

  # This machine as one JSON object, with what was just done ($1):
  #   listen         the machine it plays, from where; null: its own sound
  #   playing        its speaker (matrix-snapclient) is running
  #   speakerPaused  when a pause stopped its speaker
  #   away           its sound plays on these machines instead of here
  #   playersPaused  the players a pause stopped here
  #   addresses      its local-network addresses, for a phone on one
  voice_self_json() {
    local listen=null away=null speaker_paused=null players_paused=null playing=false addresses
    if [ -e "$VOICE_STATE_DIR/listen" ]; then
      listen="$(jq -cn --arg host "$(voice_value listen host)" --arg address "$(voice_value listen address)" \
        --arg port "$(voice_value listen port)" --arg since "$(voice_value listen since)" \
        '{ host: $host, address: $address, port: ($port | tonumber? // 1704), since: $since }')"
    fi
    if systemctl --user is-active --quiet "$VOICE_UNIT" 2>/dev/null; then playing=true; fi
    if [ -e "$VOICE_STATE_DIR/speaker-paused" ]; then
      speaker_paused="$(jq -cn --arg s "$(voice_value speaker-paused since)" '$s')"
    fi
    if [ -e "$VOICE_STATE_DIR/away" ]; then
      away="$(jq -cn --arg to "$(voice_value away to)" --arg since "$(voice_value away since)" \
        '{ to: ($to | split(" ") | map(select(. != ""))), since: $since }')"
    fi
    if [ -e "$VOICE_STATE_DIR/players-paused" ]; then
      players_paused="$(jq -cn --arg p "$(voice_value players-paused players)" --arg since "$(voice_value players-paused since)" \
        '{ players: ($p | split(" ") | map(select(. != ""))), since: $since }')"
    fi
    addresses="$(voice_local_addresses | jq -Rsc 'split("\n") | map(select(. != ""))')"
    jq -cn --arg host "$CURRENT_HOST" --argjson port "''${VOICE_PORT:-1704}" --argjson addresses "$addresses" \
      --argjson listen "$listen" --argjson playing "$playing" --argjson speakerPaused "$speaker_paused" \
      --argjson away "$away" --argjson playersPaused "$players_paused" --arg did "$VOICE_DID" \
      '{ host: $host, reached: true, kind: "nixos", voice: true, port: $port, addresses: $addresses,
         listen: $listen, playing: $playing, speakerPaused: $speakerPaused, away: $away,
         playersPaused: $playersPaused, did: $did }'
  }

  # Puts WirePlumber's list of chosen outputs back as it was (names, newest
  # first): taking the choice away empties the list, and each choice after
  # goes on top, so the oldest goes first.
  voice_restore_sinks() {
    local -a names=("$@")
    local i
    voice_choose_sink "" || return 1
    for ((i = ''${#names[@]} - 1; i >= 0; i--)); do
      voice_choose_sink "{\"name\":\"''${names[i]}\"}" || return 1
    done
  }

  # Its own sound plays here again: the default output it had back.
  voice_self_home() {
    local -a sinks=()
    if [ -e "$VOICE_STATE_DIR/away" ]; then
      read -r -a sinks <<< "$(voice_value away sinks)"
      if voice_restore_sinks "''${sinks[@]}"; then
        rm -f "$VOICE_STATE_DIR/away"
        voice_did "its sound plays here again"
      else
        voice_did "could not give the default output back (pw-metadata failed)"
      fi
    elif [ "$(voice_sink_name "$(voice_chosen_sink)")" = "$VOICE_SINK" ]; then
      # Away with no note of it (the file gone): the list without matrix-voice.
      mapfile -t sinks < <(voice_chosen_sinks)
      if voice_restore_sinks "''${sinks[@]}"; then voice_did "its sound plays here again"; fi
    fi
  }

  # It stops playing another machine's sound.
  voice_self_quiet() {
    local host
    host="$(voice_value listen host)"
    rm -f "$VOICE_STATE_DIR/listen" "$VOICE_STATE_DIR/speaker-paused"
    systemctl --user stop "$VOICE_UNIT" 2>/dev/null || true
    if [ -n "$host" ]; then voice_did "stopped playing $host's sound"; fi
  }

  # It plays another machine's sound: <host> <address> <port>.
  voice_self_listen() {
    local host="$1" address="$2" port="$3"
    # Never both: the speaker would play into the sink that sends this
    # machine's sound away, and round again.
    voice_self_home
    mkdir -p "$VOICE_STATE_DIR"
    printf 'host=%s\naddress=%s\nport=%s\nsince=%s\n' "$host" "$address" "$port" "$(voice_since)" \
      > "$VOICE_STATE_DIR/listen"
    rm -f "$VOICE_STATE_DIR/speaker-paused"
    if systemctl --user restart "$VOICE_UNIT" 2>/dev/null; then
      voice_did "plays $host's sound"
    else
      voice_did "could not start $VOICE_UNIT: journalctl --user -t matrix-snapclient"
    fi
  }

  # Its sound plays on these machines (<host>…) instead of here.
  voice_self_away() {
    local to="$*" sinks since
    if [ -e "$VOICE_STATE_DIR/listen" ]; then voice_self_quiet; fi
    if [ -e "$VOICE_STATE_DIR/away" ]; then
      sinks="$(voice_value away sinks)"
      since="$(voice_value away since)"
    else
      if ! voice_ensure_sink; then
        voice_did "PipeWire has no $VOICE_SINK output, so its sound still plays here"
        return 0
      fi
      sinks="$(voice_chosen_sinks | paste -sd' ' -)"
      if ! voice_choose_sink "{\"name\":\"$VOICE_SINK\"}"; then
        voice_did "could not change the default output (pw-metadata failed)"
        return 0
      fi
      since="$(voice_since)"
    fi
    mkdir -p "$VOICE_STATE_DIR"
    printf 'to=%s\nsinks=%s\nsince=%s\n' "$to" "$sinks" "$since" > "$VOICE_STATE_DIR/away"
    voice_did "its sound plays on ''${to// /, }, not here"
  }

  # Pauses the players playing here, and notes which, for resume.
  voice_self_pause() {
    local player since
    local -a before=() paused=()
    if [ -e "$VOICE_STATE_DIR/players-paused" ]; then
      read -r -a before <<< "$(voice_value players-paused players)"
    fi
    while IFS= read -r player; do
      if [ "$(playerctl -p "$player" status 2>/dev/null || true)" = Playing ] \
        && playerctl -p "$player" pause 2>/dev/null; then
        paused+=("$player")
      fi
    done < <(voice_players)
    if [ "''${#paused[@]}" -eq 0 ]; then
      if [ "''${#before[@]}" -gt 0 ]; then voice_did "already paused"; else voice_did "no player was playing here"; fi
      return 0
    fi
    since="$(voice_value players-paused since)"
    mkdir -p "$VOICE_STATE_DIR"
    printf 'players=%s\nsince=%s\n' "''${before[*]} ''${paused[*]}" "''${since:-$(voice_since)}" \
      > "$VOICE_STATE_DIR/players-paused"
    voice_did "paused ''${paused[*]}"
  }

  voice_self_resume() {
    local player
    local -a players=() played=()
    if [ ! -e "$VOICE_STATE_DIR/players-paused" ]; then
      voice_did "no player here was paused"
      return 0
    fi
    read -r -a players <<< "$(voice_value players-paused players)"
    for player in "''${players[@]}"; do
      if playerctl -p "$player" play 2>/dev/null; then played+=("$player"); fi
    done
    rm -f "$VOICE_STATE_DIR/players-paused"
    if [ "''${#played[@]}" -gt 0 ]; then
      voice_did "plays ''${played[*]} again"
    else
      voice_did "the players it paused are gone"
    fi
  }

  voice_self_speaker_pause() {
    if [ -e "$VOICE_STATE_DIR/listen" ] && [ ! -e "$VOICE_STATE_DIR/speaker-paused" ]; then
      printf 'since=%s\n' "$(voice_since)" > "$VOICE_STATE_DIR/speaker-paused"
      systemctl --user stop "$VOICE_UNIT" 2>/dev/null || true
      voice_did "stopped playing $(voice_value listen host)'s sound"
    fi
  }

  voice_self_speaker_resume() {
    if [ -e "$VOICE_STATE_DIR/speaker-paused" ]; then
      rm -f "$VOICE_STATE_DIR/speaker-paused"
      if [ -e "$VOICE_STATE_DIR/listen" ]; then
        systemctl --user start "$VOICE_UNIT" 2>/dev/null || true
        voice_did "plays $(voice_value listen host)'s sound again"
      fi
    fi
  }

  # `matrix voice self <action> [<argument>…]`: this machine's part, which
  # the machine running `matrix voice` asks of each one. One JSON object.
  voice_self() {
    local action="''${1:-state}" arg
    local -a args=()
    if [ "$#" -gt 0 ]; then shift; fi
    for arg in "$@"; do
      if [ "$arg" != --json ]; then args+=("$arg"); fi
    done
    VOICE_DID=""
    if [ "$VOICE_ENABLED" != true ]; then
      jq -cn --arg host "$CURRENT_HOST" \
        '{ host: $host, reached: true, kind: "nixos", voice: false, did: "no snapcast module here" }'
      return 0
    fi
    voice_session_env
    case "$action" in
      state) ;;
      listen)
        if [ "''${#args[@]}" -ne 3 ]; then fail "matrix voice self listen <host> <address> <port>"; return 1; fi
        voice_self_listen "''${args[@]}"
        ;;
      quiet) voice_self_quiet ;;
      away) voice_self_away "''${args[@]}" ;;
      home) voice_self_home ;;
      pause) voice_self_pause ;;
      resume) voice_self_resume ;;
      speaker-pause) voice_self_speaker_pause ;;
      speaker-resume) voice_self_speaker_resume ;;
      *) fail "unknown: matrix voice self $action"; return 1 ;;
    esac
    voice_self_json
  }

  # --- asking the machines --------------------------------------------------------

  # An answer for a machine that could not be asked (reached false), or
  # cannot take part (reached true).
  voice_without() {
    jq -cn --arg host "$1" --arg kind "$2" --argjson reached "$3" --arg did "$4" \
      '{ host: $host, reached: $reached, kind: $kind, voice: false, addresses: [], listen: null,
         playing: false, speakerPaused: null, away: null, playersPaused: null, did: $did }'
  }

  # Another computer, through its own matrix, over SSH.
  voice_ask_nixos() {
    local host="$1" remote out err errfile rc=0
    shift
    remote="MATRIX_VOICE_FROM=$(printf '%q' "$CURRENT_HOST") $(printf '%q ' /run/current-system/sw/bin/matrix voice self "$@" --json)"
    errfile="$(mktemp)"
    # Expanded here on purpose: $remote is already quoted for the far side.
    # shellcheck disable=SC2029
    out="$(timeout 60 ssh "''${SSH_OPTS[@]}" -p "''${VOICE_SSHPORT[$host]}" "''${VOICE_USER[$host]}@''${VOICE_IP[$host]}" \
      "$remote" 2>"$errfile")" || rc=$?
    err="$(tail -n 1 "$errfile")"
    rm -f "$errfile"
    if [ "$rc" -eq 255 ] || [ "$rc" -eq 124 ]; then
      voice_without "$host" nixos false "could not reach it over SSH: ''${err:-it took too long}"
    elif ! jq -ce 'select(type == "object" and has("host"))' <<< "$out" 2>/dev/null; then
      voice_without "$host" nixos true "its matrix has no voice yet: rebuild it"
    fi
  }

  # One key of the phone program's key=value lines: voice_kv <lines> <key>.
  voice_kv() { sed -n "s/^$2=//p" <<< "$1" | head -n 1 || true; }

  # The phone, through voice-android.sh over SSH, answering in the same
  # shape as a computer. While a pause stopped its app, listen is what the
  # app played, to play again. ownOutput and sendOutput: MPD's outputs Phone
  # and Snapcast are on; null when MPD has no Phone output (its app plays its
  # music then). `outputs <on|off> <on|off>` sets those two.
  voice_ask_android() {
    local host="$1" action="$2" address="''${3:-}" port="''${4:-}" phone=on send=off out err errfile rc=0 paused
    local mpd_port="''${VOICE_MPD_PORT:-6600}"
    if [ -n "''${VOICE_NO_MPD[$host]:-}" ]; then mpd_port=0; fi
    if [ "$action" = outputs ]; then
      phone="$address"
      send="$port"
      address=""
      port=""
    fi
    errfile="$(mktemp)"
    out="$({
      printf 'VOICE_ACTION=%q\nVOICE_ADDRESS=%q\nVOICE_PORT=%q\nVOICE_SINCE=%q\nVOICE_PHONE=%q\nVOICE_SEND=%q\nVOICE_MPD_PORT=%q\n' \
        "$action" "$address" "$port" "$(voice_since)" "$phone" "$send" "$mpd_port"
      cat "$VOICE_ANDROID"
    } | timeout 60 ssh "''${SSH_OPTS[@]}" -p "''${VOICE_SSHPORT[$host]}" "''${VOICE_USER[$host]}@''${VOICE_IP[$host]}" \
      bash -s 2>"$errfile")" || rc=$?
    err="$(tail -n 1 "$errfile")"
    rm -f "$errfile"
    if [ "$rc" -eq 255 ] || [ "$rc" -eq 124 ] || [ -z "$out" ]; then
      voice_without "$host" android false "could not reach it over SSH: ''${err:-it took too long}"
      return 0
    fi
    paused="$(voice_kv "$out" speaker_paused)"
    jq -cn --arg host "$host" --arg app "$(voice_kv "$out" app)" --arg playing "$(voice_kv "$out" playing)" \
      --arg address "$(voice_kv "$out" host)" --arg port "$(voice_kv "$out" port)" --arg ips "$(voice_kv "$out" ips)" \
      --arg paused "$paused" --arg players "$(voice_kv "$out" players_paused)" \
      --arg own "$(voice_kv "$out" own_output)" --arg send "$(voice_kv "$out" send_output)" \
      --arg error "$(voice_kv "$out" error)" --argjson phonePort "''${VOICE_PHONE_PORT:-1704}" '
        ($paused | split(" ")) as $p
        | { host: $host, reached: true, kind: "android", voice: ($app == "yes"), port: $phonePort,
            addresses: ($ips | split(" ") | map(select(. != ""))),
            listen: (if $playing == "yes" and $address != "" then
                       { host: null, address: $address, port: ($port | tonumber? // $phonePort), since: "" }
                     elif $paused != "" then
                       { host: null, address: $p[0], port: ($p[1] | tonumber? // $phonePort), since: "" }
                     else null end),
            playing: ($playing == "yes"),
            ownOutput: (if $own == "" then null else $own == "1" end),
            sendOutput: (if $send == "" then null else $send == "1" end),
            speakerPaused: (if $paused == "" then null else ($p[2:] | join(" ")) end),
            away: null,
            playersPaused: (if $players == "" then null else { players: ["MPD"], since: $players } end),
            did: (if $error != "" then $error elif $app == "no" then "no Snapcast app on it" else "" end) }'
  }

  # Asks one machine (state, or an action of its kind) and prints its answer.
  voice_ask() {
    local host="$1"
    shift
    if [ "$host" = "$CURRENT_HOST" ]; then
      ( voice_self "$@" ) || voice_without "$host" nixos true "matrix voice self $1 failed here"
    elif [ "''${VOICE_KIND[$host]}" = android ]; then
      voice_ask_android "$host" "$@"
    else
      voice_ask_nixos "$host" "$@"
    fi
  }

  # Every machine's state into VOICE_STATE, all asked at once.
  voice_gather() {
    local dir host
    dir="$(mktemp -d)"
    for host in "''${VOICE_HOSTS[@]}"; do
      voice_ask "$host" state > "$dir/$host" 2>/dev/null &
    done
    wait
    for host in "''${VOICE_HOSTS[@]}"; do
      VOICE_STATE[$host]="$(cat "$dir/$host" 2>/dev/null || true)"
      if [ -z "''${VOICE_STATE[$host]}" ]; then
        VOICE_STATE[$host]="$(voice_without "$host" "''${VOICE_KIND[$host]}" false "no answer")"
      fi
    done
    rm -rf "$dir"
  }

  # Does an action on one machine: its new state goes into VOICE_STATE, what
  # it did into VOICE_DIDS.
  voice_apply() {
    local host="$1" answer did
    shift
    answer="$(voice_ask "$host" "$@")"
    VOICE_STATE[$host]="$answer"
    did="$(jq -r '.did // empty' <<< "$answer" 2>/dev/null || true)"
    voice_note "$host" "$did"
  }

  voice_note() {
    [ -n "$2" ] || return 0
    if [ -n "''${VOICE_DIDS[$1]:-}" ]; then VOICE_DIDS[$1]="''${VOICE_DIDS[$1]}; $2"; else VOICE_DIDS[$1]="$2"; fi
  }

  # The phone says nothing of what it did, only what it plays after: the
  # note goes in once its app is seen playing.
  voice_note_playing() {
    if [ "$(voice_get "$1" .playing)" = true ]; then voice_note "$1" "$2"; fi
  }

  # --- reading the answers ------------------------------------------------------------

  # A value from a machine's answer (a jq path); nothing when absent.
  voice_get() {
    jq -r "($2) | if . == null then empty else tostring end" <<< "''${VOICE_STATE[$1]:-null}" 2>/dev/null || true
  }

  voice_known() { [ -n "''${VOICE_IP[$1]:-}" ]; }

  voice_ready() { [ "$(voice_get "$1" .reached)" = true ] && [ "$(voice_get "$1" .voice)" = true ]; }

  # Which machine an address is, as <asker> sees it: 127.0.0.1 is itself,
  # then the tailnet's addresses, then the machines' local ones. An address
  # none of them has comes back as it is.
  voice_name_of() {
    local address="$1" asker="$2" host
    case "$address" in
      "") return 0 ;;
      127.0.0.1 | localhost | ::1) printf '%s' "$asker"; return 0 ;;
    esac
    for host in "''${VOICE_HOSTS[@]}"; do
      if [ "''${VOICE_IP[$host]}" = "$address" ]; then printf '%s' "$host"; return 0; fi
    done
    for host in "''${VOICE_HOSTS[@]}"; do
      if jq -e --arg a "$address" 'any(.addresses[]?; split("/")[0] == $a)' <<< "''${VOICE_STATE[$host]:-null}" >/dev/null 2>&1; then
        printf '%s' "$host"
        return 0
      fi
    done
    printf '%s' "$address"
  }

  # The machine whose sound <host> plays (or would, paused); nothing when it
  # plays its own or none.
  voice_src_of() {
    local name
    if [ "''${VOICE_KIND[$1]}" = android ]; then
      name="$(voice_name_of "$(voice_get "$1" .listen.address)" "$1")"
      if [ "$name" != "$1" ]; then printf '%s' "$name"; fi
    else
      voice_get "$1" .listen.host
    fi
  }

  # Whether the phone plays its MPD music on MPD's own output (Phone), not
  # through its app: MPD's output type "phone".
  voice_direct() { [ -n "$(voice_get "$1" .ownOutput)" ]; }

  # The phone's MPD outputs Phone and Snapcast, as `outputs` takes them:
  # "on off" is its music here only.
  voice_outputs() {
    local own=off send=off
    if [ "$(voice_get "$1" .ownOutput)" = true ]; then own=on; fi
    if [ "$(voice_get "$1" .sendOutput)" = true ]; then send=on; fi
    printf '%s %s' "$own" "$send"
  }

  # Whether <host>'s own sound plays on it: a computer's unless it is away,
  # the phone's while MPD's Phone output is on (or its app plays its MPD).
  voice_plays_own() {
    if [ "''${VOICE_KIND[$1]}" = android ] && voice_direct "$1"; then
      [ "$(voice_get "$1" .ownOutput)" = true ]
    elif [ "''${VOICE_KIND[$1]}" = android ]; then
      [ "$(voice_get "$1" .playing)" = true ] && [ -n "$(voice_get "$1" .listen.address)" ] \
        && [ "$(voice_name_of "$(voice_get "$1" .listen.address)" "$1")" = "$1" ]
    else
      [ -z "$(voice_get "$1" .away)" ]
    fi
  }

  # The machines playing <host>'s sound, one per line.
  voice_speakers_of() {
    local host
    for host in "''${VOICE_HOSTS[@]}"; do
      if [ "$host" != "$1" ] && [ "$(voice_src_of "$host")" = "$1" ]; then printf '%s\n' "$host"; fi
    done
  }

  # a.b.c.d as one number; fails on anything else.
  voice_ip_number() {
    [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    # 10#: an octet written with a leading zero is still decimal.
    printf '%s' $(( (10#''${BASH_REMATCH[1]} << 24) | (10#''${BASH_REMATCH[2]} << 16)
      | (10#''${BASH_REMATCH[3]} << 8) | 10#''${BASH_REMATCH[4]} ))
  }

  # Whether an address is on the network of "ip/prefix".
  voice_same_network() {
    local bits="''${1#*/}" a b mask
    [[ $bits =~ ^[0-9]+$ ]] && [ "$bits" -ge 1 ] && [ "$bits" -le 32 ] || return 1
    a="$(voice_ip_number "''${1%/*}")" || return 1
    b="$(voice_ip_number "$2")" || return 1
    mask=$(( (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
    [ $(( a & mask )) -eq $(( b & mask )) ]
  }

  # Where <speaker> plays <source> from: the phone from the source's address
  # on a local network they share (its hotspot, the same Wi-Fi), so no
  # Tailscale relay is in between; otherwise the tailnet address.
  voice_address_for() {
    local src="$1" speaker="$2" mine theirs
    if [ "''${VOICE_KIND[$speaker]}" = android ] && [ "''${VOICE_KIND[$src]}" = nixos ]; then
      while IFS= read -r mine; do
        while IFS= read -r theirs; do
          if voice_same_network "$mine" "''${theirs%/*}"; then
            printf '%s' "''${mine%/*}"
            return 0
          fi
        done < <(voice_get "$speaker" '.addresses[]?')
      done < <(voice_get "$src" '.addresses[]?')
    fi
    printf '%s' "''${VOICE_IP[$src]}"
  }

  voice_port_of() {
    if [ "''${VOICE_KIND[$1]}" = android ]; then printf '%s' "''${VOICE_PHONE_PORT:-1704}"; else voice_get "$1" .port; fi
  }

  # --- the screen -------------------------------------------------------------------

  voice_join() { local IFS=,; printf '%s' "$*" | sed 's/,/, /g'; }

  # One row per machine: where its sound plays, what it plays, and what is
  # worth knowing (a pause, a speaker not running, what this run did).
  voice_table() {
    local title="$1" host src own on plays note
    local -a where=() notes=() to=()
    table_begin "$title"
    table_columns machine "its sound plays on" "it plays" note
    for host in "''${VOICE_HOSTS[@]}"; do
      notes=()
      if [ "$(voice_get "$host" .reached)" != true ]; then
        table_row "$(cell bold "$host")" "$(cell error "?")" "$(cell error "?")" "$(cell dim "$(voice_get "$host" .did)")"
        continue
      fi
      if [ "$(voice_get "$host" .voice)" != true ]; then
        note="$(voice_get "$host" .did)"
        if [ "''${VOICE_KIND[$host]}" = nixos ] && [ "$note" = "no snapcast module here" ]; then
          note="no snapcast module here (modules/system/services/snapcast)"
        fi
        table_row "$(cell bold "$host")" "$(cell muted "—")" "$(cell muted "—")" "$(cell dim "$note")"
        continue
      fi

      where=()
      own=0
      if voice_plays_own "$host"; then where+=(here); own=1; fi
      while IFS= read -r src; do where+=("$src"); done < <(voice_speakers_of "$host")
      read -r -a to <<< "$(voice_get "$host" '.away.to | join(" ")')"
      if [ "''${#where[@]}" -eq 0 ] && [ "''${#to[@]}" -gt 0 ]; then
        on="$(cell warning "$(voice_join "''${to[@]}") (not playing it)")"
      elif [ "''${#where[@]}" -eq 0 ]; then
        on="$(cell muted "nowhere")"
      elif [ "$own" = 1 ] && [ "''${#where[@]}" -eq 1 ]; then
        on="$(cell success "here")"
      else
        on="$(cell accent "$(voice_join "''${where[@]}")")"
      fi

      src="$(voice_src_of "$host")"
      if [ -n "$src" ] && [ -n "$(voice_get "$host" .speakerPaused)" ]; then
        plays="$(cell warning "$src's sound, paused")"
      elif [ -n "$src" ] && [ "$(voice_get "$host" .playing)" = true ]; then
        plays="$(cell accent "$src's sound")"
      elif [ -n "$src" ]; then
        plays="$(cell error "$src's sound, not running")"
        if [ "''${VOICE_KIND[$host]}" = nixos ]; then
          notes+=("its speaker stopped: journalctl --user -t matrix-snapclient on it")
        fi
      elif [ "$own" = 1 ] && [ "''${VOICE_KIND[$host]}" = android ]; then
        plays="its own music (MPD)"
      elif [ "$own" = 1 ]; then
        plays="its own sound"
      else
        plays="$(cell muted "nothing")"
      fi

      if [ -n "$(voice_get "$host" .playersPaused)" ]; then
        notes+=("paused: $(voice_get "$host" '.playersPaused.players | join(", ")') (matrix voice resume)")
      fi
      if [ -n "''${VOICE_DIDS[$host]:-}" ]; then
        notes+=("''${VOICE_DIDS[$host]}")
      elif [ -n "$(voice_get "$host" .did)" ]; then
        notes+=("$(voice_get "$host" .did)")
      fi
      note=""
      if [ "''${#notes[@]}" -gt 0 ]; then note="$(printf '%s · ' "''${notes[@]}")"; note="''${note% · }"; fi
      table_row "$(cell bold "$host")" "$on" "$plays" "$(cell dim "$note")"
    done
    table_end
  }

  voice_print() {
    if [ "$VOICE_JSON_OUT" = 1 ]; then
      local host
      for host in "''${VOICE_HOSTS[@]}"; do
        jq -c --arg did "''${VOICE_DIDS[$host]:-}" 'if $did != "" then .did = $did else . end' <<< "''${VOICE_STATE[$host]}"
      done | jq -s .
    else
      voice_table "$1"
    fi
  }

  # --- matrix voice <from> to <host>… / back ---------------------------------------

  # Makes <src>'s sound play on the machines named, and only there; with no
  # <src>, every machine plays its own sound again. What an earlier route
  # changed goes back first, so one route stands at a time.
  voice_route() {
    local src="$1" host t m address port seen speaker_src want before_src before_outputs
    shift
    local -a speakers=()
    local -A involved=()
    local self_named=0

    if [ -n "$src" ] && [ -n "''${VOICE_NO_MPD[$src]:-}" ]; then
      fail "$src can play another machine's sound, but has no MPD source"
      return 1
    fi

    for host in "$src" "$@"; do
      [ -n "$host" ] || continue
      if ! voice_known "$host"; then
        fail "no machine named $host; the machines: ''${VOICE_HOSTS[*]}"
        return 1
      fi
    done
    for t in "$@"; do
      if [ "$t" = "$src" ]; then self_named=1; continue; fi
      seen=0
      for m in "''${speakers[@]}"; do if [ "$m" = "$t" ]; then seen=1; fi; done
      if [ "$seen" = 0 ]; then speakers+=("$t"); fi
    done

    # A speaker connects to the source for its sound: only one that may reach
    # it (matrix.machine.access). A test phone plays nothing
    # of a main machine's; a main machine may play a test phone's.
    for t in "''${speakers[@]}"; do
      if [ -n "$src" ] && [[ "''${VOICE_REACHES[$t]:-}" != *",$src,"* ]]; then
        fail "$t may not reach $src (matrix.machine.access), and a machine plays another's sound by connecting to it"
        return 1
      fi
    done

    voice_gather
    for host in "$src" "''${speakers[@]}"; do
      [ -n "$host" ] || continue
      if ! voice_ready "$host"; then
        fail "$host cannot take part: $(voice_get "$host" .did)"
        voice_print "voice: nothing changed"
        return 1
      fi
    done

    # A phone an earlier route touched: it played another machine, or its
    # music played elsewhere. Noted before anything changes.
    for m in "''${VOICE_HOSTS[@]}"; do
      if [ "''${VOICE_KIND[$m]}" = android ] && { [ -n "$(voice_src_of "$m")" ] || [ -n "$(voice_speakers_of "$m")" ] \
        || { voice_direct "$m" && [ "$(voice_outputs "$m")" != "on off" ]; }; }; then
        involved[$m]=1
      fi
    done

    # 1. The machines named play the source's sound.
    for t in "''${speakers[@]}"; do
      # A phone whose music an earlier route sent away plays it here again.
      if [ "''${VOICE_KIND[$t]}" = android ] && voice_direct "$t" && [ "$(voice_outputs "$t")" != "on off" ]; then
        voice_apply "$t" outputs on off
      fi
      port="$(voice_port_of "$src")"
      address="$(voice_address_for "$src" "$t")"
      speaker_src="$(voice_src_of "$t")"
      if [ "$speaker_src" = "$src" ] && [ "$(voice_get "$t" .listen.address)" = "$address" ] \
        && [ -z "$(voice_get "$t" .speakerPaused)" ]; then
        continue
      fi
      if [ "''${VOICE_KIND[$t]}" = android ]; then
        voice_apply "$t" listen "$address" "$port"
        voice_note_playing "$t" "plays $src's sound"
      else
        voice_apply "$t" listen "$src" "$address" "$port"
      fi
    done

    # 2. The source plays it itself only when named too.
    if [ -n "$src" ]; then
      if [ "''${VOICE_KIND[$src]}" = android ] && voice_direct "$src"; then
        # MPD's Phone output plays it here, Snapcast sends it to the others;
        # the app stops what an earlier route had it play.
        if [ "''${#speakers[@]}" -eq 0 ]; then want="on off"
        elif [ "$self_named" = 1 ]; then want="on on"
        else want="off on"; fi
        if [ "$(voice_outputs "$src")" != "$want" ] || [ "$(voice_get "$src" .playing)" = true ] \
          || [ -n "$(voice_get "$src" .speakerPaused)" ]; then
          voice_apply "$src" outputs "''${want% *}" "''${want#* }"
          if [ "$want" = "off on" ] && [ "$(voice_outputs "$src")" = "off on" ]; then
            voice_note "$src" "its music plays on $(voice_join "''${speakers[@]}"), not here"
          fi
        fi
      elif [ "''${VOICE_KIND[$src]}" = android ]; then
        if [ "''${#speakers[@]}" -gt 0 ] && [ "$self_named" = 0 ]; then
          if [ "$(voice_get "$src" .playing)" = true ] || [ -n "$(voice_get "$src" .speakerPaused)" ]; then
            voice_apply "$src" stop
            if [ "$(voice_get "$src" .playing)" != true ]; then
              voice_note "$src" "its music plays on $(voice_join "''${speakers[@]}"), not here"
            fi
          fi
        elif ! voice_plays_own "$src"; then
          voice_apply "$src" listen 127.0.0.1 "''${VOICE_PHONE_PORT:-1704}"
          voice_note_playing "$src" "plays its own music again"
        fi
      elif [ "''${#speakers[@]}" -gt 0 ] && [ "$self_named" = 0 ]; then
        if [ "$(voice_get "$src" '.away.to | join(" ")')" != "''${speakers[*]}" ] || [ -n "$(voice_get "$src" .listen)" ]; then
          voice_apply "$src" away "''${speakers[@]}"
        fi
      else
        if [ -n "$(voice_get "$src" .listen)" ]; then voice_apply "$src" quiet; fi
        if [ -n "$(voice_get "$src" .away)" ]; then voice_apply "$src" home; fi
      fi
    fi

    # 3. Every other machine an earlier route touched gets its own sound back.
    for m in "''${VOICE_HOSTS[@]}"; do
      [ "$m" != "$src" ] || continue
      seen=0
      for t in "''${speakers[@]}"; do if [ "$t" = "$m" ]; then seen=1; fi; done
      [ "$seen" = 0 ] || continue
      voice_ready "$m" || continue
      if [ "''${VOICE_KIND[$m]}" = android ]; then
        if [ -n "''${involved[$m]:-}" ] && voice_direct "$m"; then
          before_src="$(voice_src_of "$m")"
          before_outputs="$(voice_outputs "$m")"
          voice_apply "$m" outputs on off
          if [ "$before_outputs" != "on off" ] && [ "$(voice_outputs "$m")" = "on off" ]; then
            voice_note "$m" "plays its own music again"
          elif [ -n "$before_src" ] && [ "$(voice_get "$m" .playing)" != true ]; then
            voice_note "$m" "stopped playing $before_src's sound"
          fi
        elif [ -n "''${involved[$m]:-}" ] && [ -n "''${VOICE_NO_MPD[$m]:-}" ]; then
          voice_apply "$m" stop
        elif [ -n "''${involved[$m]:-}" ]; then
          voice_apply "$m" listen 127.0.0.1 "''${VOICE_PHONE_PORT:-1704}"
          voice_note_playing "$m" "plays its own music again"
        fi
      else
        if [ -n "$(voice_get "$m" .listen)" ]; then voice_apply "$m" quiet; fi
        if [ -n "$(voice_get "$m" .away)" ]; then voice_apply "$m" home; fi
      fi
    done

    if [ -n "$src" ] && [ "''${#speakers[@]}" -gt 0 ]; then
      log_output --journal --tag matrix-voice --service voice --command route --status success \
        --name "$src → $(voice_join "''${speakers[@]}")" \
        --log "$src's sound plays on $(voice_join "''${speakers[@]}")$([ "$self_named" = 1 ] && printf ' and on %s itself' "$src")" >&2
      voice_print "voice: $src's sound plays on $(voice_join "''${speakers[@]}")"
    else
      log_output --journal --tag matrix-voice --service voice --command back --status success \
        --name "every machine" --log "every machine plays its own sound again" >&2
      voice_print "voice: every machine plays its own sound"
    fi
  }

  # --- matrix voice pause / resume ---------------------------------------------------

  # The machine whose sound a pause or resume is about, when none is named:
  # one whose players a pause stopped (resume), the one other machines play
  # now, or else this one.
  voice_pick_source() {
    local action="$1" host
    if [ "$action" = resume ]; then
      for host in "''${VOICE_HOSTS[@]}"; do
        if [ -n "$(voice_get "$host" .playersPaused)" ]; then printf '%s' "$host"; return 0; fi
      done
    fi
    for host in "''${VOICE_HOSTS[@]}"; do
      if [ -n "$(voice_speakers_of "$host")" ]; then printf '%s' "$host"; return 0; fi
    done
    printf '%s' "$CURRENT_HOST"
  }

  # The phone's MPD, from here over the tailnet: pause it if it plays, or
  # play it again if a pause stopped it.
  voice_mpc() {
    local host="$1"
    shift
    MPD_HOST="''${VOICE_IP[$host]}" MPD_PORT="''${VOICE_MPD_PORT:-6600}" timeout 10 mpc "$@" 2>/dev/null
  }

  voice_mpd() {
    local host="$1" action="$2" playing
    if [ "$action" = pause ]; then
      playing="$(voice_mpc "$host" status | sed -n 2p || true)"
      if [[ $playing != "[playing]"* ]]; then
        voice_note "$host" "MPD was not playing"
      elif voice_mpc "$host" -q pause; then
        voice_apply "$host" players-paused
        voice_note "$host" "paused MPD"
      else
        voice_note "$host" "could not reach MPD on port ''${VOICE_MPD_PORT:-6600}"
      fi
    elif [ -n "$(voice_get "$host" .playersPaused)" ]; then
      if voice_mpc "$host" -q play; then
        voice_apply "$host" players-resumed
        voice_note "$host" "plays MPD again"
      else
        voice_note "$host" "could not reach MPD on port ''${VOICE_MPD_PORT:-6600}"
      fi
    else
      voice_note "$host" "MPD was not paused by matrix voice"
    fi
  }

  voice_pause() {
    local action="$1" src="''${2:-}" host
    local -a speakers=()
    if [ -n "$src" ] && ! voice_known "$src"; then
      fail "no machine named $src; the machines: ''${VOICE_HOSTS[*]}"
      return 1
    fi
    voice_gather
    [ -n "$src" ] || src="$(voice_pick_source "$action")"
    if [ -n "''${VOICE_NO_MPD[$src]:-}" ]; then
      fail "Use the media controls on $src for its own player"
      return 1
    fi
    if ! voice_ready "$src"; then
      fail "$src cannot take part: $(voice_get "$src" .did)"
      voice_print "voice: nothing changed"
      return 1
    fi
    mapfile -t speakers < <(voice_speakers_of "$src")

    if [ "$action" = pause ]; then
      # The players first: what is still on its way plays out.
      if [ "''${VOICE_KIND[$src]}" = android ]; then voice_mpd "$src" pause; else voice_apply "$src" pause; fi
      for host in "''${speakers[@]}"; do
        voice_apply "$host" speaker-pause
        if [ "''${VOICE_KIND[$host]}" = android ] && [ "$(voice_get "$host" .playing)" != true ]; then
          voice_note "$host" "stopped playing $src's sound"
        fi
      done
      log_output --journal --tag matrix-voice --service voice --command pause --status success \
        --name "$src" --log "$src's sound paused" >&2
      voice_print "voice: $src's sound paused"
    else
      # The machines playing it first, so nothing is missed while they connect.
      for host in "''${speakers[@]}"; do
        if [ -n "$(voice_get "$host" .speakerPaused)" ]; then
          voice_apply "$host" speaker-resume
          if [ "''${VOICE_KIND[$host]}" = android ]; then voice_note_playing "$host" "plays $src's sound again"; fi
        fi
      done
      if [ "''${VOICE_KIND[$src]}" = android ]; then voice_mpd "$src" resume; else voice_apply "$src" resume; fi
      log_output --journal --tag matrix-voice --service voice --command resume --status success \
        --name "$src" --log "$src's sound resumed" >&2
      voice_print "voice: $src's sound resumed"
    fi
  }

  # --- matrix voice -----------------------------------------------------------------

  cmd_voice() {
    local arg src
    local -a words=()
    VOICE_JSON_OUT=0
    for arg in "$@"; do
      case "$arg" in
        --json) VOICE_JSON_OUT=1 ;;
        *) words+=("$arg") ;;
      esac
    done
    voice_init
    set -- "''${words[@]}"

    case "''${1:-}" in
      self)
        shift
        voice_self "$@"
        ;;
      "")
        voice_gather
        voice_print "voice: where each machine's sound plays"
        ;;
      to)
        shift
        if [ "$#" -eq 0 ]; then fail "matrix voice to <host>…: name a machine"; return 1; fi
        voice_route "$CURRENT_HOST" "$@"
        ;;
      from)
        shift
        if [ "$#" -ne 1 ]; then fail "matrix voice from <host>: name one machine"; return 1; fi
        voice_route "$1" "$CURRENT_HOST"
        ;;
      back) voice_route "" ;;
      pause | resume)
        if [ "$#" -gt 2 ]; then fail "matrix voice $1 [<host>]: one machine at most"; return 1; fi
        voice_pause "$1" "''${2:-}"
        ;;
      *)
        if [ "''${2:-}" = to ] && [ "$#" -ge 3 ]; then
          src="$1"
          shift 2
          voice_route "$src" "$@"
        else
          fail "unknown: matrix voice $*"
          echo >&2
          help_output voice >&2
          return 1
        fi
        ;;
    esac
  }
''
