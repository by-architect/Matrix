# drive-recover-script — the root helper behind matrix-drive-remount@
# (./default.nix): unmount a drive, reset its USB link if the disk does not
# answer, mount it again from fstab. Returns the script text.
{ ... }:

''
  # Everything goes to the journal under matrix-drive-remount, where the run
  # that asked for the remount points (`journalctl -u matrix-drive-remount@…`).
  # The run writes its own records too; these are the helper's side of it.
  say() {
    log_output --journal --tag matrix-drive-remount \
      --service drive-recover --command remount --status "$1" --name "''${MNT:-}" --log "$2"
  }

  is_declared() {
    local drive
    for drive in "''${DRIVES[@]}"; do
      [ "$drive" = "$1" ] && return 0
    done
    return 1
  }

  # Is the drive's own file system mounted at <mount>? Not `mountpoint`: on a
  # drive that is mounted only while used (services.drive-automount) the
  # folder always holds an autofs placeholder, mounted or not.
  is_mounted() {
    findmnt --nocanonicalize -rn -t noautofs --mountpoint "$1" >/dev/null 2>&1
  }

  # Does systemd know this unit (from fstab, or a file)?
  unit_known() {
    [ "$(systemctl show -P LoadState "$1" 2>/dev/null)" = loaded ]
  }

  # The device the drive's fstab entry names: "UUID=…" and "LABEL=…" looked
  # up, a /dev path followed to the real node. Empty while it is not there.
  fstab_source() {
    findmnt --nocanonicalize --fstab -n -o SOURCE --mountpoint "$1" 2>/dev/null | head -n 1
  }

  resolve_device() {
    case "$1" in
      UUID=* | LABEL=* | PARTUUID=* | PARTLABEL=*) findfs "$1" 2>/dev/null || true ;;
      /dev/*) readlink -f "$1" 2>/dev/null || true ;;
    esac
  }

  # Wait until the fstab source is a block device again, then print it.
  wait_for_device() {
    local src="$1" dev i
    for ((i = 0; i < SETTLE_SECONDS; i++)); do
      dev="$(resolve_device "$src")"
      if [ -n "$dev" ] && [ -b "$dev" ]; then
        printf '%s\n' "$dev"
        return 0
      fi
      udevadm settle --timeout=2 2>/dev/null || true
      sleep 1
    done
    return 1
  }

  # The sysfs folder of the USB device a disk hangs off: walk up from the
  # block device until a folder looks like a USB device (idVendor) and can be
  # switched off and on (authorized). Nothing for a disk that is not on USB.
  usb_device_of() {
    local sys
    sys="$(readlink -f "/sys/class/block/$(basename "$1")" 2>/dev/null)" || return 1
    while [ -n "$sys" ] && [ "$sys" != / ] && [ "$sys" != /sys ]; do
      if [ -f "$sys/idVendor" ] && [ -f "$sys/authorized" ]; then
        printf '%s\n' "$sys"
        return 0
      fi
      sys="$(dirname "$sys")"
    done
    return 1
  }

  # Autosuspend off for this disk's USB device: the link stays powered.
  keep_awake() {
    local usb
    usb="$(usb_device_of "$1")" || return 0
    if [ -w "$usb/power/control" ]; then
      echo on > "$usb/power/control" 2>/dev/null || true
    fi
  }

  # Does the disk answer a small read, past the page cache? A disk whose link
  # is stuck fails this even when the kernel still lists it.
  answers_reads() {
    timeout 30 dd if="$1" of=/dev/null bs=64k count=16 iflag=direct status=none 2>/dev/null
  }

  # Unplug and replug in software: the kernel drops the device and finds it
  # again, as if the cable had been pulled. May come back under a new name
  # (sdc rather than sdb), which is why the fstab source is looked up again.
  usb_reset() {
    local usb
    usb="$(usb_device_of "$1")" || return 1
    echo 0 > "$usb/authorized" || return 1
    sleep 3
    echo 1 > "$usb/authorized" || return 1
  }

  cmd_keep_awake() {
    local drive src dev
    for drive in "''${DRIVES[@]}"; do
      src="$(fstab_source "$drive")"
      [ -n "$src" ] || continue
      dev="$(resolve_device "$src")"
      [ -n "$dev" ] && [ -b "$dev" ] || continue
      keep_awake "$dev"
    done
  }

  cmd_remount() {
    local src dev unit automount rc
    MNT="$1"

    # The polkit rule already limits which instances the user may start; this
    # is the same rule from the inside, for a start made any other way.
    if ! is_declared "$MNT"; then
      say fail "$MNT is not one of the drives this helper may remount (services.drive-recover.drives)"
      exit 2
    fi

    src="$(fstab_source "$MNT")"
    if [ -z "$src" ]; then
      say fail "$MNT has no fstab entry, so there is nothing to mount it again from"
      exit 1
    fi
    say started "remounting $MNT ($src)"

    if is_mounted "$MNT"; then
      # Usually the very run that hit the error still holds files open on it.
      # A lazy unmount detaches the drive now and lets them go when they exit,
      # which is what a dead drive needs: they cannot finish anyway. Only the
      # drive's own file system: an automount placeholder under it stays, so
      # the drive still mounts on use afterwards.
      if ! umount "$MNT" 2>/dev/null && ! umount -l "$MNT"; then
        say fail "could not unmount $MNT"
        exit 1
      fi
    fi

    # A drive mounted only while used: a mount that kept failing can leave
    # its automount failed (systemd stops after too many failed starts), and
    # then nothing mounts it on use any more. Clearing that, and starting the
    # automount again, works even while the disk is unplugged. systemd
    # refuses to start it over a drive that is still mounted.
    automount="$(systemd-escape --path --suffix=automount "$MNT")"
    unit="$(systemd-escape --path --suffix=mount "$MNT")"
    if unit_known "$automount"; then
      systemctl reset-failed "$automount" "$unit" 2>/dev/null || true
      if ! systemctl is-active --quiet "$automount"; then
        if timeout 60 systemctl start "$automount" 2>/dev/null; then
          say warn "$automount was not running; started it again"
        else
          say warn "$automount is not running and did not start; journalctl -u '$automount'"
        fi
      fi
    fi

    if ! dev="$(wait_for_device "$src")"; then
      say fail "the disk for $MNT ($src) is not connected; nothing to mount"
      exit 1
    fi

    if ! answers_reads "$dev"; then
      if [ "$RESET_USB" = 1 ] && usb_reset "$dev"; then
        say warn "$dev did not answer reads, so its USB connection was reset"
        if ! dev="$(wait_for_device "$src")"; then
          say fail "the disk for $MNT did not come back after the USB reset"
          exit 1
        fi
      fi
      if ! answers_reads "$dev"; then
        say fail "$dev does not answer reads; the disk, its cable or its enclosure may be failing"
        exit 1
      fi
    fi
    keep_awake "$dev"

    # Through the drive's own mount unit when it has one, so systemd checks
    # the file system first (fsck) and mounts it with the fstab options
    # (owner, umask) exactly as at boot; over an automount placeholder, its
    # idle timer then applies as usual. The check after a drop took over
    # three minutes on a 1 TB exFAT drive, and plain `mount` must not race
    # it, so that is only for a drive systemd does not know at all.
    if unit_known "$unit"; then
      systemctl reset-failed "$unit" 2>/dev/null || true
      rc=0
      timeout 900 systemctl start "$unit" 2>/dev/null || rc=$?
      if [ "$rc" -ne 0 ] && ! is_mounted "$MNT"; then
        say fail "$unit did not start (exit $rc); its log: journalctl -u '$unit', and the file system check's: journalctl -u 'systemd-fsck@*'"
        exit 1
      fi
    else
      timeout 180 mount "$MNT" 2>/dev/null || true
    fi
    if ! is_mounted "$MNT"; then
      say fail "$MNT did not mount again from $dev"
      exit 1
    fi

    # The first read wakes the disk; a slow one takes its time.
    if ! timeout 120 ls -A "$MNT" >/dev/null 2>&1; then
      say fail "$MNT is mounted again but still cannot be read"
      exit 1
    fi
    say success "remounted $MNT from $dev"
  }

  if help_wanted "$@"; then help_output "$@"; exit 0; fi
  case "''${1:-}" in
    --keep-awake) cmd_keep_awake ;;
    --json) help_output --json ;;
    /*) cmd_remount "$1" ;;
    *) help_output >&2; exit 2 ;;
  esac
''
