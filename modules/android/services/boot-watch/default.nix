# boot-watch — each start of the phone, written down where `matrix log boot` reads it.
#
# The PCs note each start in the journal (security-manager's boot watcher); a phone has no journal.
# This runs once at each start of the phone, and again at each build, when it finds the same start
# and says nothing:
#
#   1. When the phone started: btime in /proc/stat (Seraph's view of /proc has no boot_id). The
#      clock can still move after a start (the network sets it), so a start within two minutes of
#      the one noted last is the same one.
#   2. A new start is a record of its own, in every machine's shape (host, date, service, command,
#      status, ..., log), marked as an alert, appended to a file in the login user's home, which
#      the PCs read over SSH: `matrix log boot` (every machine), the desktop popups, and the
#      "Matrix" room on mjolnir, where a start notifies at once. With Android's own reason for it
#      (sys.boot.reason: reboot,userrequested, kernel_panic, cold,powerkey, ...).
#
# The PCs find the file without being told (matrix/system/matrix: a phone's
# <home>/.local/share/matrix/<host>-boot.json); a path set in the phone's host file, in
# matrix.machine.logs.logPaths as "boot", wins.
#
# Use it: import it in a phone's hosts/<name>/default.nix, and set user (the SSH user).
{ config, lib, pkgs, ... }:
let
  cfg = config.services.boot-watch;
  user = config.users.users.${cfg.user};
in
{
  options.services.boot-watch = {
    user = lib.mkOption {
      type = lib.types.str;
      description = "The login (SSH) user whose home gets the file, so the PCs can read it.";
    };

    file = lib.mkOption {
      type = lib.types.str;
      default = "${user.home}/.local/share/matrix/${config.networking.hostName}-boot.json";
      defaultText = lib.literalExpression ''"<user's home>/.local/share/matrix/<host>-boot.json"'';
      description = ''
        The records, one JSON object per line. The PCs read this path by default; another one must
        be in the phone's host file, in matrix.machine.logs.logPaths, as "boot".
      '';
    };
  };

  config.systemd.services.boot-watch = {
    description = "Writes down each start of the phone";
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.jq pkgs.coreutils pkgs.gawk ];
    environment = {
      HOST = config.networking.hostName;
      FILE = cfg.file;
      # By name: an app's user has its uid on the phone only (users.users.<name>.androidApp).
      OWNER = "${user.name}:${user.group}";
      HOME_DIR = user.home;
    };
    script = ''
      state=/var/lib/boot-watch/last
      boot=$(awk '/^btime/ { print $2 }' /proc/stat)
      [ -n "$boot" ] || { echo "no start time in /proc/stat"; exit 1; }

      last=$(cat "$state" 2> /dev/null || echo 0)
      if [ $((boot > last ? boot - last : last - boot)) -lt 120 ]; then
        echo "this start ($(date -d "@$boot" '+%Y-%m-%d %H:%M')) is written down already"
        exit 0
      fi

      # The file and the folders above it belong to the login user, with the label its other files
      # have: root's would be unreadable over SSH.
      own() {
        chown "$OWNER" "$1"
        /system/bin/restorecon "$1" > /dev/null 2>&1 || true
      }
      dir="$HOME_DIR"
      for part in $(dirname "''${FILE#"$HOME_DIR"/}" | tr / ' '); do
        dir="$dir/$part"
        [ -d "$dir" ] || { mkdir "$dir"; own "$dir"; }
      done
      [ -f "$FILE" ] || { : > "$FILE"; own "$FILE"; }

      reason=$(/system/bin/getprop sys.boot.reason 2> /dev/null)
      [ -n "$reason" ] || reason=$(/system/bin/getprop ro.boot.bootreason 2> /dev/null)
      now=$(date +%s)
      if [ "$(date -d "@$boot" +%F)" = "$(date +%F)" ]; then at=$(LC_ALL=C date -d "@$boot" +%H:%M); else at=$(LC_ALL=C date -d "@$boot" '+%d %b %H:%M'); fi
      text="Started at $at''${reason:+ ($reason)}"

      # One record, as security-manager writes them on the PCs.
      jq -cn --arg host "$HOST" --arg date "$(date -d "@$now" +%Y-%m-%dT%H:%M:%S%:z)" \
        --arg data "booted=$(date -d "@$boot" +%Y-%m-%dT%H:%M:%S%:z)''${reason:+ reason=$reason}" \
        --arg log "$text" --arg epoch "$now" \
        '{host: $host, date: $date, service: "android", command: "boot", status: "started", name: null,
          source: null, target: null, total: null, size: null, data: $data, log: $log, epoch: $epoch,
          alert: true}' >> "$FILE"
      echo "$boot" > "$state.new"
      mv "$state.new" "$state"
      echo "$text"
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "boot-watch";
    };
  };
}
