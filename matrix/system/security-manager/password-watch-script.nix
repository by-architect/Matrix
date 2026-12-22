# password-watch-script — security-manager's password watcher (./default.nix):
# every wrong password typed on this machine, by any program — the lock
# screen, sudo, su, polkit's admin prompt, the login screen, SSH.
#
# PAM writes one "authentication failure" line per wrong try, under the
# program that asked, and that line is the record; unix_chkpwd's "password
# check failed" usually repeats it, so it is left out. SSH's own "Failed
# password … from <address>" says where it came from instead.
#
# Each one is a fail record marked as an alert, under its own tag: `matrix log
# password`, the monitor, the "Matrix" room (where it notifies at once) and the
# desktop popup (notify.enable) all read it from there. The journal is
# followed from where the last run stopped (follow-lib), so a wrong password
# typed at boot, before this started, or while it was restarting, still
# comes, once. Needs STATE_DIR from the preamble. Returns the script text.
{ ... }:

''
  set -uo pipefail

  CURSOR_FILE="$STATE_DIR/password.cursor"
  US=$'\x1f'

  # Where it was typed, as a person would say it.
  where_of() {
    case "$1" in
      *lock* | dankshell | quickshell | kscreensaver) echo "at the lock screen" ;;
      sudo | sudo-i) echo "at a sudo prompt" ;;
      su | su-l) echo "at an su prompt" ;;
      polkit-1) echo "in an admin prompt (polkit)" ;;
      login | greetd | sddm | gdm-password | lightdm) echo "at the login screen" ;;
      sshd) echo "over SSH" ;;
      *) echo "at $1" ;;
    esac
  }

  # Fields are joined with US (0x1f), not a tab: tab is whitespace to `read`,
  # so an empty field (no address, for anything but SSH) vanished and the next
  # one slid into its place — every wrong sudo password said "from sudo".
  #
  # Every entry the journal gives comes out as a line, a match or not, so its
  # cursor is kept even when it was nothing.
  follow_journal "$CURSOR_FILE" --grep 'authentication failure|Failed password for' \
    | jq --unbuffered -r '
        (.MESSAGE // "" | if type == "string" then . else "" end) as $m
        | (.SYSLOG_IDENTIFIER // ._COMM // "" | if type == "string" then . else "" end) as $prog
        | ((.__REALTIME_TIMESTAMP // "0") | tonumber? // 0 | . / 1000000 | floor) as $t
        | (if ($m | test("pam_unix\\([^:]+:auth\\): authentication failure")) then
             ($m | capture("pam_unix\\((?<svc>[^:]+):auth\\)")) as $s
             | ($m | capture(".* user=(?<user>\\S*)") // { user: "" }) as $u
             | ($m | capture(" tty=(?<tty>\\S*)") // { tty: "" }) as $y
             # SSH says more in its own line, below.
             | if $s.svc == "sshd" then ["", "", "", "", ""]
               else [$s.svc, $u.user, "", $prog, $y.tty] end
           elif ($m | test("^Failed password for ")) then
             ($m | capture("^Failed password for (invalid user )?(?<user>\\S+) from (?<ip>\\S+)"))
             | ["sshd", .user, .ip, $prog, ""]
           else ["", "", "", "", ""] end) as $f
        | [(.__CURSOR // ""), ($t | tostring)] + $f
        | map(tostring | gsub("[\u001f\n]"; " ")) | join("\u001f")' 2> /dev/null \
    | while IFS="$US" read -r cursor t svc user ip prog tty; do
        if [ -n "$svc" ]; then
          who="''${user:-someone}"
          from=""
          [ -n "$ip" ] && from=" from $ip"
          log_output --journal --tag matrix-security-manager-password \
            --service security-manager --command password --status fail \
            --name "$who" --data "via=$svc program=$prog''${tty:+ tty=$tty}''${ip:+ from=$ip}" \
            --log "Wrong password for $who $(where_of "$svc")$from$(late_note "$t")" --alert
        fi
        journal_handled "$CURSOR_FILE" "$cursor"
      done
''
