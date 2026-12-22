# drive-lib — checks a drive before a run writes to it, and brings it back
# when it stops answering. Shared by the sync and backup runners and by
# `matrix sync drives`; default.nix adds it to each of them (mkApp extraLibs).
# Returns the script text.
{ ... }:

''
  # --- drives ------------------------------------------------------------------
  #
  # A USB disk can be mounted and still not work: after its connection drops
  # and comes back, every read and write fails with "Input/output error"
  # while `mountpoint` keeps saying yes. A run that trusted the mount failed
  # deep inside rsync or borg, and the record said little about why. So a run
  # whose side lives on such a drive (requireMount) probes it first, spots the
  # same fault in rsync's and borg's output, and tries to bring the drive back
  # by remounting it through the root helper (matrix-drive-remount@, from
  # services.drive-recover).
  #
  # A drive that is mounted only while used (services.drive-automount) is
  # usually idle when a run starts: the probe's first read mounts it, after
  # checking that its disk is plugged in at all, and drive_hold keeps it
  # mounted until the run ends.
  #
  # Every caller defines `drive_log <status> <text> [--alert]`, so the records
  # land under its own service and name.

  # How long a drive may take. The first read wakes a disk that spun down,
  # which on a slow USB enclosure takes tens of seconds; after that, a minute
  # for one small write is already a sick disk.
  DRIVE_WAKE_SECONDS="''${DRIVE_WAKE_SECONDS:-120}"
  DRIVE_IO_SECONDS="''${DRIVE_IO_SECONDS:-60}"
  # The first use of an idle auto-mounted drive mounts it, and the first
  # mount after the disk was plugged in, reset or booted with waits for its
  # file system check: over three minutes on a 1 TB exFAT drive holding
  # 300,000 files.
  DRIVE_MOUNT_SECONDS="''${DRIVE_MOUNT_SECONDS:-600}"
  # Remounts per run before giving up, and the pause between them.
  DRIVE_TRIES="''${DRIVE_TRIES:-3}"
  DRIVE_RETRY_SECONDS="''${DRIVE_RETRY_SECONDS:-30}"
  # Exit status for "the drive is broken and remounting did not help":
  # EX_IOERR. The units list it in RestartPreventExitStatus, so systemd does
  # not loop on a dead disk; the timer tries again at the next interval.
  DRIVE_FAULT_EXIT=74
  # Which drives the root helper may remount, written by drive-recover.
  DRIVE_RECOVER_CONFIG="''${DRIVE_RECOVER_CONFIG:-/etc/matrix/drive-recover.json}"

  DRIVE_FAULT=""
  DRIVE_TRIES_USED=0
  DRIVE_HOLD_PID=""
  declare -a DRIVE_RSYNC_FLAGS=()

  # --- auto-mounted drives (services.drive-automount) ---------------------------
  #
  # Such a drive's folder holds an autofs placeholder while the drive is idle:
  # `mountpoint` says yes although the disk is not mounted, and the first
  # program that looks inside mounts it. So "mounted" below means the drive's
  # own file system, never the placeholder. Use --nocanonicalize for both
  # mountinfo and fstab. Resolving the path can block on an automount
  # before the timed read in drive_probe even starts.

  # Is the drive's own file system mounted at <mount>?
  drive_mounted() {
    findmnt --nocanonicalize -rn -t noautofs --mountpoint "$1" >/dev/null 2>&1
  }

  # Is <mount> an automount placeholder right now (mounted on top or idle)?
  drive_automount_active() {
    findmnt --nocanonicalize -rn -t autofs --mountpoint "$1" >/dev/null 2>&1
  }

  # One of <mount>'s options in fstab, by name: "x-systemd.idle-timeout"
  # gives "2min", a flag like "x-systemd.automount" gives itself. Nothing
  # when fstab does not have it.
  drive_fstab_option() {
    local opt
    while IFS= read -r opt; do
      case "$opt" in
        "$2") printf '%s\n' "$opt"; return 0 ;;
        "$2="*) printf '%s\n' "''${opt#*=}"; return 0 ;;
      esac
    done < <(findmnt --nocanonicalize --fstab -rn -o OPTIONS --mountpoint "$1" 2>/dev/null | head -n 1 | tr ',' '\n')
    return 1
  }

  # Is <mount> meant to be auto-mounted, whether or not its automount runs?
  drive_automount_declared() {
    drive_fstab_option "$1" x-systemd.automount >/dev/null
  }

  # The device fstab names for <mount>, as a path: UUID=… and LABEL=… become
  # their /dev/disk/by-* links (findmnt -r escapes a space as \x20, the way
  # udev names those links). Nothing when fstab has no entry for it.
  drive_device() {
    local src
    src="$(findmnt --nocanonicalize --fstab -rn -o SOURCE --mountpoint "$1" 2>/dev/null | head -n 1)"
    case "$src" in
      UUID=*) printf '/dev/disk/by-uuid/%s\n' "''${src#UUID=}" ;;
      LABEL=*) printf '/dev/disk/by-label/%s\n' "''${src#LABEL=}" ;;
      PARTUUID=*) printf '/dev/disk/by-partuuid/%s\n' "''${src#PARTUUID=}" ;;
      PARTLABEL=*) printf '/dev/disk/by-partlabel/%s\n' "''${src#PARTLABEL=}" ;;
      ?*) printf '%s\n' "$src" ;;
    esac
  }

  # Is the disk behind <mount> plugged in? Only a clear "no" counts: a source
  # that is not a /dev path (a network share) is left to the mount to judge.
  drive_connected() {
    local dev
    dev="$(drive_device "$1")"
    case "$dev" in
      /dev/*) [ -b "$dev" ] ;;
      *) return 0 ;;
    esac
  }

  # drive_hold <mount>: keep an auto-mounted drive mounted until this run
  # ends. Its idle timer counts only open files and folders, and a run has
  # stretches with none (asking a phone for its battery, the gap between two
  # borg calls), so a helper sits in the drive's top folder for as long as
  # this script's own process lives (tail --pid). Nothing for a drive that
  # stays mounted anyway.
  drive_hold() {
    drive_release
    drive_automount_active "$1" || return 0
    ( cd -- "$1" && exec tail --pid="$$" -f /dev/null ) </dev/null >/dev/null 2>&1 &
    DRIVE_HOLD_PID=$!
  }

  drive_release() {
    if [ -n "$DRIVE_HOLD_PID" ]; then
      kill "$DRIVE_HOLD_PID" 2>/dev/null || true
      DRIVE_HOLD_PID=""
    fi
  }

  # The words a failing disk or a dropped USB link puts in an error message:
  # EIO above all, and what the kernel says once it has given up on a device.
  drive_fault_text() {
    case "$1" in
      *"Input/output error"* | *"[Errno 5]"* | *"Read-only file system"* | *"[Errno 30]"* \
        | *"Transport endpoint is not connected"* | *"No such device"* \
        | *"Stale file handle"* | *"Structure needs cleaning"*) return 0 ;;
    esac
    return 1
  }

  # drive_probe <mount>: 0 when the drive works, 1 when it is not mounted (or,
  # auto-mounted, when its disk is not plugged in), 2 when it is there but
  # does not work. DRIVE_FAULT says why, in words. An idle auto-mounted drive
  # is mounted by the probe's first read.
  #
  # FCT_DISABLE: the probe file is not a file anybody made, and the fct shims
  # would otherwise log its removal on every run.
  drive_probe() {
    local mnt="$1" out probe token wait="$DRIVE_WAKE_SECONDS"
    DRIVE_FAULT=""
    if drive_automount_active "$mnt"; then
      # Idle is normal for this drive: the read below mounts it. Not when
      # its disk is unplugged, though: the read would wait for the disk and
      # then fail with "No such device", which looks like a broken drive.
      if ! drive_mounted "$mnt"; then
        if ! drive_connected "$mnt"; then
          DRIVE_FAULT="$mnt is not mounted, and its disk ($(drive_device "$mnt")) is not plugged in"
          return 1
        fi
        wait="$DRIVE_MOUNT_SECONDS"
      fi
    elif ! mountpoint -q "$mnt" 2>/dev/null; then
      DRIVE_FAULT="$mnt is not mounted"
      if drive_automount_declared "$mnt"; then
        DRIVE_FAULT="$DRIVE_FAULT, and its automount ($(systemd-escape --path --suffix=automount "$mnt")) is not running"
      fi
      return 1
    fi

    # Reading the folder wakes the disk (and mounts an idle auto-mounted
    # one), and fails at once on a dead link.
    if ! out="$(timeout "$wait" ls -A "$mnt" 2>&1 >/dev/null)"; then
      DRIVE_FAULT="reading $mnt failed: ''${out:-no answer within $wait seconds}"
      return 2
    fi
    if drive_automount_active "$mnt" && ! drive_mounted "$mnt"; then
      DRIVE_FAULT="$mnt did not mount when it was read"
      return 2
    fi

    # Writing a small file, flushing it to the disk, reading it back and
    # removing it. A drive the kernel turned read-only, or one that accepts
    # writes into its cache and never stores them, fails here and not halfway
    # through a run.
    probe="$mnt/.matrix-drive-probe-$(uname -n)-$$"
    token="probe $(date +%s) $$"
    if ! out="$(printf '%s\n' "$token" | timeout "$DRIVE_IO_SECONDS" dd of="$probe" conv=fsync status=none 2>&1)"; then
      FCT_DISABLE=1 timeout 10 rm -f -- "$probe" 2>/dev/null || true
      DRIVE_FAULT="writing to $mnt failed: ''${out:-no answer within $DRIVE_IO_SECONDS seconds}"
      return 2
    fi
    if [ "$(timeout "$DRIVE_IO_SECONDS" cat -- "$probe" 2>/dev/null || true)" != "$token" ]; then
      FCT_DISABLE=1 timeout 10 rm -f -- "$probe" 2>/dev/null || true
      DRIVE_FAULT="$mnt took a write but did not give the same data back"
      return 2
    fi
    if ! out="$(FCT_DISABLE=1 timeout "$DRIVE_IO_SECONDS" rm -f -- "$probe" 2>&1)"; then
      DRIVE_FAULT="removing a file on $mnt failed: ''${out:-no answer within $DRIVE_IO_SECONDS seconds}"
      return 2
    fi
    return 0
  }

  # Can this host remount <mount>? Only a drive the root helper lists: the
  # polkit rule lets this user start it for exactly those, and asking for
  # anything else would only fail three times, half a minute apart.
  drive_recoverable() {
    [ -r "$DRIVE_RECOVER_CONFIG" ] || return 1
    jq -e --arg m "$1" '(.drives // []) | index($m) != null' "$DRIVE_RECOVER_CONFIG" >/dev/null 2>&1
  }

  # The helper's unit for one mount point: matrix-drive-remount@<escaped>.
  drive_remount_unit() {
    systemd-escape --path --template=matrix-drive-remount@.service "$1"
  }

  # drive_recover <mount>: remount the drive until the probe passes, at most
  # DRIVE_TRIES times in one run however many times it is called. Success
  # once the drive works again.
  drive_recover() {
    local mnt="$1" unit out rc
    if ! drive_recoverable "$mnt"; then
      drive_log fail "$DRIVE_FAULT. This host has no remount helper for $mnt (services.drive-recover.drives), so it cannot be brought back from here." --alert
      return 1
    fi
    unit="$(drive_remount_unit "$mnt")"

    while [ "$DRIVE_TRIES_USED" -lt "$DRIVE_TRIES" ]; do
      DRIVE_TRIES_USED=$((DRIVE_TRIES_USED + 1))
      drive_log warn "remounting $mnt, try $DRIVE_TRIES_USED of $DRIVE_TRIES: $DRIVE_FAULT"

      # The system manager, not --user: the helper runs as root. `start` waits
      # for a oneshot to finish and fails when it does. A little longer than
      # the helper's own limit (TimeoutStartSec, 20 minutes: a USB reset, then
      # the file system check), so it is never cut off halfway.
      rc=0
      out="$(timeout 1260 systemctl start "$unit" 2>&1)" || rc=$?
      if [ "$rc" -ne 0 ]; then
        drive_log warn "the remount of $mnt did not finish ($(printf '%s' "''${out:-exit $rc}" | tail -1 | tr -d '\r')); its own log: journalctl -u '$unit'"
      fi

      if drive_probe "$mnt"; then
        drive_log success "$mnt works again after remount $DRIVE_TRIES_USED of $DRIVE_TRIES" --alert
        # The old hold (if any) sits on the mount the helper took away.
        drive_hold "$mnt"
        return 0
      fi

      if [ "$DRIVE_TRIES_USED" -lt "$DRIVE_TRIES" ]; then
        sleep "$DRIVE_RETRY_SECONDS"
      fi
    done
    return 1
  }

  # drive_guard <mount>: make sure the drive works before a run writes to it,
  # and keep it mounted for the rest of the run (drive_hold).
  #   0  it works, perhaps after a remount
  #   1  not mounted, and this host cannot mount it: the caller decides, as
  #      before this check existed (a sync skips, a backup fails)
  #   2  broken, and remounting did not help: the caller stops with
  #      DRIVE_FAULT_EXIT
  drive_guard() {
    local mnt="$1" rc=0
    drive_probe "$mnt" || rc=$?
    if [ "$rc" -eq 0 ]; then
      drive_hold "$mnt"
      return 0
    fi
    if [ "$rc" -eq 1 ] && ! drive_recoverable "$mnt"; then
      return 1
    fi
    drive_log fail "$DRIVE_FAULT" --alert
    drive_recover "$mnt" && return 0
    return 2
  }

  # drive_check_output <mount> <command output>: did a failed rsync or borg
  # run fail because of the drive? Only when the output names a drive error
  # AND the drive itself fails the probe now — an EIO while reading a bad
  # file on the source disk is not this drive's fault, and remounting the
  # target would not help it.
  drive_check_output() {
    drive_fault_text "$2" || return 1
    drive_probe "$1" && return 1
    return 0
  }

  # rsync options for a pair whose target is on such a drive. A hung write
  # on a sick disk must time out instead of holding the run forever, and a
  # half-copied big file is kept for the next try rather than started again.
  # exFAT, FAT and NTFS store no Unix owners or permissions and round file
  # times, so rsync is told not to set what cannot be stored, and to accept
  # a one-second difference in time instead of copying every file again.
  drive_rsync_flags() {
    local mnt="$1" fstype
    DRIVE_RSYNC_FLAGS=(--timeout=600 --partial-dir=.rsync-partial)
    # The drive's own type, not "autofs" from an auto-mounted drive's
    # placeholder underneath it.
    fstype="$(findmnt --nocanonicalize -rn -t noautofs -o FSTYPE --mountpoint "$mnt" 2>/dev/null | tail -n 1 || true)"
    [ -n "$fstype" ] || fstype="$(findmnt -n -o FSTYPE --target "$mnt" 2>/dev/null || true)"
    case "$fstype" in
      exfat | vfat | msdos | fat | ntfs | ntfs3 | fuseblk)
        DRIVE_RSYNC_FLAGS+=(--no-perms --no-owner --no-group --modify-window=1)
        ;;
    esac
  }
''
