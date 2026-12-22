# password-watch — every wrong PIN, password or pattern typed on the phone's lock screen, and every
# fingerprint it did not know, written down where `matrix log password` reads it.
#
# The PCs do this with security-manager's password watcher (the journal's "authentication
# failure" lines); a phone has no journal and writes no line for a wrong PIN. What it has:
#
#   1. Android's own count of wrong guesses, per user (dumpsys lock_settings, SoftwareRateLimiter):
#      numFailures, and when the last one was (timeSinceBootOfLastFailure). It is read every 2
#      seconds. The time is what tells a new wrong guess, not the count: a right PIN typed right
#      after a wrong one sets the count back to 0, but not that time.
#   2. Android's log (logcat) for the fingerprint sensor: "onAuthenticationFailed" from the
#      fingerprint reader is a finger it did not know.
#
# Each one is a record of its own, as every machine's logs are (host, date, service, command,
# status, ..., log), appended to a file in the login user's home, which the PCs read over SSH:
# `matrix log password` (every machine), the monitor (Security), the desktop popups, and the
# "Matrix" room on mjolnir, where a wrong PIN notifies at once, every time. A wrong PIN is "fail"
# (an alert); a fingerprint miss is "warn", posted quietly: a wet finger is not someone else.
#
# What it saw last is kept (/var/lib/password-watch), so a restart (each build) reports nothing
# twice, and a wrong guess made while it was down is still reported, once.
#
# Use it: import it in a phone's hosts/<name>/default.nix, and set user (the SSH user).
{ config, lib, pkgs, ... }:
let
  cfg = config.services.password-watch;
  user = config.users.users.${cfg.user};
in
{
  options.services.password-watch = {
    user = lib.mkOption {
      type = lib.types.str;
      description = "The login (SSH) user whose home gets the file, so the PCs can read it.";
    };

    file = lib.mkOption {
      type = lib.types.str;
      default = "${user.home}/.local/share/matrix/${config.networking.hostName}-password.json";
      defaultText = lib.literalExpression ''"<user's home>/.local/share/matrix/<host>-password.json"'';
      description = ''
        The records, one JSON object per line. The PCs read this path by default
        (matrix/system/matrix); another one must be in the phone's host file, in
        matrix.machine.logs.logPaths, as "password".
      '';
    };
  };

  config.systemd.services.password-watch = {
    description = "Writes down every wrong PIN, password and fingerprint on the lock screen";
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.jq pkgs.coreutils pkgs.gnused pkgs.gawk ];
    environment = {
      HOST = config.networking.hostName;
      FILE = cfg.file;
      # By name: an app's user has its uid on the phone only (users.users.<name>.androidApp).
      OWNER = "${user.name}:${user.group}";
      HOME_DIR = user.home;
    };
    script = ''
      state=/var/lib/password-watch/last
      # When the phone started: Seraph's view of /proc has no boot_id.
      boot=$(awk '/^btime/ { print $2 }' /proc/stat)

      # The file and the folders above it belong to the login user, with the label its other files
      # have: root's would be unreadable over SSH.
      own() {
        chown "$OWNER" "$1"
        /system/bin/restorecon "$1" > /dev/null 2>&1 || true
      }
      prepare() {
        local dir="$HOME_DIR" part
        for part in $(dirname "''${FILE#"$HOME_DIR"/}" | tr / ' '); do
          dir="$dir/$part"
          [ -d "$dir" ] || { mkdir "$dir"; own "$dir"; }
        done
        [ -f "$FILE" ] || { : > "$FILE"; own "$FILE"; }
      }

      # One record, as security-manager writes them on the PCs. A wrong PIN is an alert, as a PC's
      # wrong password is (`matrix log … --alerts`, the desktop popups); a fingerprint miss is not.
      record() {
        local status="$1" name="$2" data="$3" text="$4" now
        now=$(date +%s)
        prepare
        jq -cn --arg host "$HOST" --arg date "$(date -d "@$now" +%Y-%m-%dT%H:%M:%S%:z)" --arg status "$status" \
          --arg name "$name" --arg data "$data" --arg log "$text" --arg epoch "$now" \
          '{host: $host, date: $date, service: "android", command: "password", status: $status, name: $name,
            source: null, target: null, total: null, size: null, data: $data, log: $log, epoch: $epoch}
           + (if $status == "fail" then {alert: true} else {} end)' >> "$FILE"
        echo "$text"
      }

      # "userId=0 3 PT6H34M51.177S" per user: the count and the last wrong guess's time.
      guesses() {
        /system/bin/dumpsys lock_settings | sed -n '/^SoftwareRateLimiter/,/^[A-Za-z]/p' | awk '
          /userId=/ { split($1, a, "="); id = a[2]; sub(",", "", id) }
          /numFailures=/ { split($1, a, "="); n[id] = a[2] }
          /timeSinceBootOfLastFailure=/ { split($1, a, "="); t[id] = a[2]; print "userId=" id, n[id], t[id] }'
      }

      who() { if [ "$1" = 0 ]; then echo "the owner"; else echo "user $1 (a second profile)"; fi; }

      # Fingerprints: Android's log from now on, the fingerprint reader's misses only.
      /system/bin/logcat -b main -v epoch -T "$(date +%s).000" -s AuthenticationPolicyService:I 2> /dev/null |
        while read -r line; do
          case $line in
            *"AuthenticationStateListener#onAuthenticationFailed"*)
              record warn "the owner" "via=fingerprint" "A fingerprint the phone does not know, on the lock screen" ;;
          esac
        done &
      # Kept now: $! changes with each < <(...) below.
      reader=$!
      trap 'kill $reader 2> /dev/null' EXIT

      # What it saw last, from an earlier run in this boot; times since boot mean nothing after one.
      declare -A seen
      if [ -f "$state" ] && [ "$(head -n 1 "$state")" = "$boot" ]; then
        while read -r id n t; do seen[$id]="$n $t"; done < <(tail -n +2 "$state")
      else
        while read -r id n t; do seen[$id]="$n $t"; done < <(guesses)
      fi

      while kill -0 $reader 2> /dev/null; do
        changed=0
        while read -r id n t; do
          read -r old_n old_t <<< "''${seen[$id]:-0 PT0S}"
          if [ "$t" != "$old_t" ] && [ "$t" != PT0S ]; then
            # The count went up from the last one seen, or started again after a right PIN.
            new=$(( n > old_n ? n - old_n : (n > 0 ? n : 1) ))
            uid=''${id#userId=}
            if [ "$new" = 1 ]; then what="A wrong PIN, password or pattern"; else what="$new wrong PINs, passwords or patterns"; fi
            record fail "$(who "$uid")" "via=lock-screen user=$uid tries=$n" \
              "$what on the lock screen ($n wrong in a row)"
          fi
          [ "''${seen[$id]:-}" = "$n $t" ] || changed=1
          seen[$id]="$n $t"
        done < <(guesses)
        if [ "$changed" = 1 ]; then
          { echo "$boot"; for id in "''${!seen[@]}"; do echo "$id ''${seen[$id]}"; done; } > "$state.new"
          mv "$state.new" "$state"
        fi
        sleep 2
      done
      echo "logcat stopped"
      exit 1
    '';
    serviceConfig = {
      StateDirectory = "password-watch";
      Restart = "always";
      RestartSec = 5;
    };
  };
}
