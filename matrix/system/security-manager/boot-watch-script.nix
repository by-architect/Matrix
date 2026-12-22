# boot-watch-script — security-manager's boot watcher (./default.nix): each
# start of this machine, each wake from sleep, and how each boot ended.
#
#   1. How the boots before this one ended, each written once: cleanly (the
#      journal says it stopped) is a success, anything else (a crash, a
#      freeze, a power cut) a fail. Best effort: a boot whose last lines were
#      lost reads as unclean. The first run writes the last bootBackfill.
#   2. This start, once per boot, as an alert: when it started, which NixOS
#      generation (and whether it is the newest), the kernel, and how the
#      boot before ended. The "Matrix" room notifies it at once.
#   3. Every wake from sleep (suspend, hibernate), as it happens, also an
#      alert: a laptop opened again is a machine that started too.
#
# What it wrote last is kept in STATE_DIR, so a restart (each rebuild) writes
# nothing twice. Needs STATE_DIR and BOOT_BACKFILL from the preamble.
# Returns the script text.
{ ... }:

''
  set -uo pipefail

  ENDED_FILE="$STATE_DIR/boot-ended"
  STARTED_FILE="$STATE_DIR/boot-started"
  WAKE_CURSOR="$STATE_DIR/wake.cursor"
  US=$'\x1f'

  boot_event() {
    log_output --journal --tag matrix-security-manager-boot --service security-manager "$@"
  }

  # success when the boot's last lines say the journal stopped (a clean
  # shutdown), fail otherwise.
  boot_status() {
    local last=""
    # Read first, then search: `journalctl | grep -q` under pipefail fails
    # whenever grep finds its match before journalctl has finished writing
    # (journalctl dies of SIGPIPE), which recorded clean shutdowns as
    # crashes.
    last="$(journalctl -b "$1" -n 5 -o json --no-pager 2> /dev/null \
      | jq -r '.MESSAGE // empty' 2> /dev/null || true)"
    if grep -qi "journal stopped" <<< "$last"; then echo success; else echo fail; fi
  }

  stamp() { date -d "@$1" -Iseconds 2> /dev/null || echo unknown; }

  # "<id>\x1f<first entry>\x1f<last entry>" (seconds) of every boot the
  # journal holds, oldest first; the last one is this boot.
  BOOTS="$(journalctl --list-boots -o json --no-pager 2> /dev/null \
    | jq -r '.[] | [.boot_id, ((.first_entry // 0) / 1000000 | floor), ((.last_entry // 0) / 1000000 | floor)]
             | map(tostring) | join("\u001f")' 2> /dev/null || true)"
  mapfile -t LIST <<< "$BOOTS"
  [ -n "''${LIST[0]:-}" ] || LIST=()
  COUNT=''${#LIST[@]}

  # --- 1. how the earlier boots ended ------------------------------------------
  if [ "$COUNT" -ge 2 ]; then
    logged="$(cat "$ENDED_FILE" 2> /dev/null || true)"
    start=-1
    if [ -n "$logged" ]; then
      for i in $(seq 0 $((COUNT - 2))); do
        [ "''${LIST[$i]%%"$US"*}" = "$logged" ] && start=$((i + 1))
      done
    fi
    # Never written, or the boot it wrote last is gone from the journal: the
    # newest few, rather than every boot the journal still remembers.
    if [ "$start" -lt 0 ]; then
      start=$((COUNT - 1 - BOOT_BACKFILL))
      [ "$start" -lt 0 ] && start=0
    fi
    for i in $(seq "$start" $((COUNT - 2))); do
      IFS="$US" read -r id first last <<< "''${LIST[$i]}"
      boot_event --command boot --status "$(boot_status "$id")" \
        --data "boot_id=$id started=$(stamp "$first") ended=$(stamp "$last")"
    done
    printf '%s\n' "''${LIST[$((COUNT - 2))]%%"$US"*}" > "$ENDED_FILE"
  fi

  # --- 2. this start ------------------------------------------------------------
  NOW_ID="$(tr -d '-' < /proc/sys/kernel/random/boot_id 2> /dev/null || true)"
  if [ -n "$NOW_ID" ] && [ "$(cat "$STARTED_FILE" 2> /dev/null || true)" != "$NOW_ID" ]; then
    booted="$(awk '/^btime/ { print $2 }' /proc/stat 2> /dev/null || true)"
    booted="''${booted:-$(date +%s)}"

    # Which generation was started: the one /run/booted-system is. A start
    # of an older one (picked in the boot menu) is said so.
    generation="" newest=""
    target="$(readlink -f /run/booted-system 2> /dev/null || true)"
    for link in /nix/var/nix/profiles/system-*-link; do
      [ -e "$link" ] || continue
      n="''${link##*/system-}"; n="''${n%-link}"
      [ -n "$target" ] && [ "$(readlink -f "$link")" = "$target" ] && generation="$n"
    done
    newest="$(readlink /nix/var/nix/profiles/system 2> /dev/null | sed -n 's/^system-\([0-9]*\)-link$/\1/p' || true)"
    which="''${generation:+generation $generation}"
    if [ -n "$generation" ] && [ -n "$newest" ] && [ "$generation" != "$newest" ]; then
      which="$which, older than the newest ($newest)"
    fi

    before="" previous=""
    if [ "$COUNT" -ge 2 ]; then
      IFS="$US" read -r prev_id _ _ <<< "''${LIST[$((COUNT - 2))]}"
      if [ "$(boot_status "$prev_id")" = success ]; then
        previous=clean
        before="; it was shut down cleanly before"
      else
        previous=unclean
        before="; it did not shut down cleanly before (a crash, a freeze or a power cut)"
      fi
    fi

    boot_event --command boot --status started --alert \
      --data "boot_id=$NOW_ID booted=$(stamp "$booted")''${generation:+ generation=$generation} kernel=$(uname -r)''${previous:+ previous=$previous}" \
      --log "Started at $(clock_of "$booted")''${which:+ ($which)}$before"
    printf '%s\n' "$NOW_ID" > "$STARTED_FILE"
  fi

  # --- 3. every wake from sleep ---------------------------------------------------
  # systemd-sleep's "System returned from sleep operation 'suspend'.", by its
  # message id (SD_MESSAGE_SLEEP_STOP), which does not change with the wording.
  follow_journal "$WAKE_CURSOR" MESSAGE_ID=8811e6df2a8e40f58a94cea26f8ebf14 \
    | jq --unbuffered -r '
        [(.__CURSOR // ""),
         ((.__REALTIME_TIMESTAMP // "0") | tonumber? // 0 | . / 1000000 | floor | tostring),
         ((.MESSAGE // "" | if type == "string" then . else "" end)
           | (capture("operation .(?<op>[a-z-]+).") // { op: "" }).op)]
        | join("\u001f")' 2> /dev/null \
    | while IFS="$US" read -r cursor t op; do
        boot_event --command wake --status started --alert --data "sleep=''${op:-unknown}" \
          --log "Woke up from sleep''${op:+ ($op)}$(late_note "$t")"
        journal_handled "$WAKE_CURSOR" "$cursor"
      done
''
