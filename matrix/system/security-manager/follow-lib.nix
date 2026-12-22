# follow-lib — what the journal watchers of security-manager share (./default.nix
# puts it before each watcher's script, through mkApp's extraLibs).
#
# A watcher follows the journal live, and keeps the journal cursor of the last
# entry it handled in a file under its state directory. Started again (a
# rebuild, a crash, the next boot), it goes on right after that entry, so a
# wrong password typed while it was down, or at boot before it started, is
# still reported, once. Returns the script text.
{ ... }:

''
  # follow_journal <cursor file> <journalctl matches…>
  #
  # Every entry the matches select, as one JSON object per line: first the
  # ones after the cursor in <cursor file>, then each new one as it is
  # written, for ever (journalctl is started again when it ends). The caller
  # reads them, and after handling one calls journal_handled with its
  # __CURSOR; the next start begins after that.
  #
  # With no cursor yet (the watcher's very first start) it begins at the
  # newest entry: what happened before the watcher existed is not news.
  follow_journal() {
    local state="$1" cursor started status
    shift
    while true; do
      cursor=""
      [ -s "$state" ] && cursor="$(head -n 1 "$state" 2>/dev/null || true)"
      if [ -z "$cursor" ]; then
        cursor="$(journalctl -n 1 -o json --no-pager 2>/dev/null | jq -r '.__CURSOR // empty' 2>/dev/null || true)"
        [ -n "$cursor" ] && journal_handled "$state" "$cursor"
      fi
      started=$SECONDS
      status=0
      # -n all: journalctl -f alone shows only the last 10 entries before it
      # follows, and would drop the rest of what was missed. Inside `if`: the
      # script runs with errexit (mkApp), and a journalctl that ended must
      # come back here, not end the watcher.
      if [ -n "$cursor" ]; then
        if ! journalctl -f -n all --after-cursor "$cursor" -o json --no-pager "$@" 2>/dev/null; then status=1; fi
      else
        if ! journalctl -f -n 0 -o json --no-pager "$@" 2>/dev/null; then status=1; fi
      fi
      # Failed at once: a cursor the journal cannot seek to (a damaged file).
      # Forget it and begin at the newest entry, rather than failing here
      # every two seconds for ever.
      if [ -n "$cursor" ] && [ "$status" != 0 ] && [ $((SECONDS - started)) -lt 2 ]; then
        rm -f "$state"
      fi
      sleep 2
    done
  }

  # journal_handled <cursor file> <cursor>: the entry is dealt with.
  journal_handled() {
    [ -n "$2" ] || return 0
    printf '%s\n' "$2" > "$1.new" 2>/dev/null && mv -f "$1.new" "$1" 2>/dev/null
    return 0
  }

  # clock_of <epoch>: "14:03", with the day when it is not today. In
  # English (LC_ALL=C), like the rest of the text: the machines' LC_TIME is
  # Turkish, which made it "28 Eki".
  clock_of() {
    if [ "$(date -d "@$1" +%F 2>/dev/null)" = "$(date +%F)" ]; then
      LC_ALL=C date -d "@$1" +%H:%M 2>/dev/null
    else
      LC_ALL=C date -d "@$1" '+%d %b %H:%M' 2>/dev/null
    fi
  }

  # late_note <epoch>: " (at 14:03)" when the entry is more than a minute
  # old (read again after a restart or at boot); nothing for one that just
  # happened. Records are dated when they are written, so this is where the
  # real time goes.
  late_note() {
    local t="''${1:-0}"
    [ "$t" -gt 0 ] 2>/dev/null || return 0
    [ $(($(date +%s) - t)) -gt 60 ] || return 0
    printf ' (at %s)' "$(clock_of "$t")"
  }
''
