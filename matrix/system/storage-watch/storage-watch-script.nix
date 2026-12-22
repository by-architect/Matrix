# storage-watch-script — the shell behind `storage-watch` (./default.nix).
#
# ./default.nix bakes in the thresholds, the timings and the log file; this
# is the rest. Returns the script text.
{ ... }:

''
  # A disk is at one of four levels, and each is logged with the status that
  # says it:
  #
  #   ok          room enough                         success
  #   warn        WARN_PERCENT used or more           warn
  #   fail        FAIL_PERCENT used or more           fail
  #   unreadable  did not say how full it is in time  warn
  #
  # Inodes count the same as space: a disk with no inodes left fails every
  # write with "No space left on device", however many gigabytes are free.

  # How far a low disk has to come back under its line before it counts as
  # better. Without it a disk sitting at 90% would log a record every minute
  # as it ticks between 89 and 90.
  MARGIN=2

  # Seconds a disk gets to say how full it is.
  READ_TIMEOUT=10

  # --- which disks --------------------------------------------------------------
  #
  # Every mounted filesystem on a real disk, once: nvme, sd, mmc, and what sits
  # on them (LUKS, LVM, RAID). Not tmpfs, overlay, network or FUSE mounts
  # (their source is not a /dev path), and not loop, zram, RAM, optical or
  # network block devices, or disk images, which are full by design. A disk
  # mounted in several places (btrfs subvolumes, /nix/store, bind mounts) is
  # one disk, named after its shortest mount point.
  #
  # Read from mountinfo by findmnt, which touches no mount, so a mount that
  # stopped answering cannot hang the list.
  #
  # One line per disk: device, type, mount point, every mount point (joined
  # with commas).
  list_disks() {
    local mounts
    if [ -n "''${STORAGE_WATCH_MOUNTS_OVERRIDE:-}" ]; then
      mounts="$(cat "$STORAGE_WATCH_MOUNTS_OVERRIDE")"
    else
      mounts="$(findmnt -J -l -o SOURCE,TARGET,FSTYPE 2>/dev/null || true)"
    fi
    [ -n "$mounts" ] || return 0
    jq -r --slurpfile exclude "$EXCLUDE_FILE" '
      def among($list): . as $x | any($list[]; . == $x);
      [ .filesystems[]
        | select((.source // "") | startswith("/dev/"))
        | .device = (.source | sub("\\[.*\\]$"; ""))
        | select(.device | test("^/dev/(loop|zram|ram|sr|nbd|fd)[0-9]") | not)
        | select((.fstype // "") | among(["squashfs", "iso9660", "udf", "swap"]) | not) ]
      | group_by(.device)
      | map(sort_by(.target | length)
            | { device: .[0].device, fstype: (.[0].fstype // "?"), mount: .[0].target,
                mounts: (map(.target) | unique) })
      | map(select(([.device] + .mounts) | any(.[]; among($exclude[0])) | not))
      | sort_by(.mount)
      | .[]
      | [.device, .fstype, .mount, (.mounts | join(","))]
      | @tsv
    ' <<< "$mounts" 2>/dev/null || true
  }

  # --- how full ------------------------------------------------------------------
  #
  # Fills D_SIZE, D_FREE (bytes), D_PCT and D_IPCT (whole percent, rounded up
  # the way df rounds). Free is what a user can still write, without the
  # blocks kept back for root: df's Avail. D_IPCT stays empty where the
  # filesystem keeps no inode count (btrfs, FAT, exFAT).
  #
  # Under a time limit, so a disk that stopped answering costs one look and
  # is reported, rather than stopping every check after it.
  read_disk() {
    local out bsize blocks bfree bavail files ffree used
    D_SIZE=0 D_FREE=0 D_PCT=0 D_IPCT=""
    out="$(timeout -k 5 "$READ_TIMEOUT" stat -f -c '%S %b %f %a %c %d' -- "$1" 2>/dev/null)" || return 1
    read -r bsize blocks bfree bavail files ffree <<< "$out"
    case "$bsize$blocks$bfree$bavail$files$ffree" in "" | *[!0-9]*) return 1 ;; esac

    used=$((blocks - bfree))
    D_SIZE=$((blocks * bsize))
    D_FREE=$((bavail * bsize))
    if [ $((used + bavail)) -gt 0 ]; then
      D_PCT=$(( (used * 100 + used + bavail - 1) / (used + bavail) ))
    fi
    if [ "$files" -gt 0 ]; then
      D_IPCT=$(( ((files - ffree) * 100 + files - 1) / files ))
    fi
    return 0
  }

  # The level one percentage puts a disk at. A disk that was already low
  # (prev) keeps that level until it is MARGIN points under the line.
  level_for() {
    local pct="$1" prev="''${2:-}" warn_at="$WARN_PERCENT" fail_at="$FAIL_PERCENT"
    if [ -z "$pct" ]; then printf ok; return 0; fi
    case "$prev" in
      fail) fail_at=$((fail_at - MARGIN)); warn_at=$((warn_at - MARGIN)) ;;
      warn) warn_at=$((warn_at - MARGIN)) ;;
    esac
    if [ "$pct" -ge "$fail_at" ]; then printf fail
    elif [ "$pct" -ge "$warn_at" ]; then printf warn
    else printf ok; fi
  }

  # The level of the disk read last, space and inodes together.
  disk_level() {
    local space inodes
    space="$(level_for "$D_PCT" "''${1:-}")"
    inodes="$(level_for "$D_IPCT" "''${1:-}")"
    case "$space $inodes" in
      *fail*) printf fail ;;
      *warn*) printf warn ;;
      *) printf ok ;;
    esac
  }

  # The physical disk(s) under a device, into D_DISK: nvme0n1 for an
  # encrypted partition on it, sda+sdb for a RAID across two. The device's own
  # name when lsblk cannot say.
  disk_of() {
    D_DISK="$(lsblk -rnso NAME,TYPE -- "$1" 2>/dev/null \
      | awk '$2 == "disk" { print $1 }' | sort -u | paste -sd+ - || true)"
    [ -n "$D_DISK" ] || D_DISK="''${1##*/}"
  }

  # "91% used, 82.3 GB free of 915.8 GB", and the inodes when they are low.
  usage_text() {
    local text
    text="$D_PCT% used, $(human_bytes "$D_FREE") free of $(human_bytes "$D_SIZE")"
    if [ -n "$D_IPCT" ] && [ "$(level_for "$D_IPCT")" != ok ]; then
      text="$text, $D_IPCT% of inodes used"
    fi
    printf '%s' "$text"
  }

  # --- watch ----------------------------------------------------------------------
  #
  # A disk is logged when it is first seen (at start, or when it is mounted),
  # when its level changes, again every REMIND_SECONDS while it stays low,
  # and every REPORT_SECONDS while it is fine, so the log also keeps a
  # history of how full each disk was. Everything else is silent.

  log_disk() {
    log_output --journal --tag matrix-storage-watch --service storage-watch \
      --command disk --status "$1" --name "$2" --source "$3" --data "$4" --log "$5"
  }

  # What a record says: the level, why it is logged (new, change, again),
  # and the level it came from.
  disk_message() {
    local level="$1" why="$2" prev="$3" usage
    if [ "$level" = unreadable ]; then
      printf 'did not say how full it is within %ss' "$READ_TIMEOUT"
      return 0
    fi
    usage="$(usage_text)"
    case "$level:$why" in
      fail:again) printf 'still almost full: %s' "$usage" ;;
      fail:*) printf 'almost full: %s' "$usage" ;;
      warn:again) printf 'still low on space: %s' "$usage" ;;
      warn:*) printf 'low on space: %s' "$usage" ;;
      ok:change)
        if [ "$prev" = unreadable ]; then
          printf 'answers again: %s' "$usage"
        else
          printf 'has room again: %s' "$usage"
        fi
        ;;
      *) printf '%s' "$usage" ;;
    esac
  }

  # The same numbers as one word each, for reading back with jq or grep.
  disk_data() {
    local dev="$1" fstype="$2" mounts="$3" data
    data="used=$D_PCT%"
    [ -n "$D_IPCT" ] && data="$data inodes=$D_IPCT%"
    data="$data type=$fstype"
    disk_of "$dev"
    data="$data disk=$D_DISK"
    case "$mounts" in *,*) data="$data mounts=$mounts" ;; esac
    printf '%s' "$data"
  }

  # Is <mount> an idle auto-mounted drive (services.drive-automount): its
  # folder holds only the autofs placeholder, and the drive mounts when
  # something uses it. From mountinfo, which mounts nothing.
  automount_idle() {
    findmnt --nocanonicalize -rn -t autofs --mountpoint "$1" >/dev/null 2>&1 \
      && ! findmnt --nocanonicalize -rn -t noautofs --mountpoint "$1" >/dev/null 2>&1
  }

  # The auto-mounted drives that are idle now, one per line. They are in no
  # table (measuring one would mount it), but they are not gone. Only those
  # fstab puts on a disk: systemd keeps placeholders of its own, like
  # /proc/sys/fs/binfmt_misc.
  idle_drives() {
    local target src
    while IFS= read -r target; do
      automount_idle "$target" || continue
      src="$(findmnt --nocanonicalize --fstab -rn -o SOURCE --mountpoint "$target" 2>/dev/null | head -n 1 || true)"
      case "$src" in
        /dev/* | UUID=* | LABEL=* | PARTUUID=* | PARTLABEL=*) printf '%s\n' "$target" ;;
      esac
    done < <(findmnt -rn -t autofs -o TARGET 2>/dev/null || true)
  }

  cmd_watch() {
    local -A LEVEL=() LAST=() SEEN=() MOUNT_OF=()
    local dev fstype mount mounts level prev why status now count=0 names="" data

    while IFS=$'\t' read -r dev fstype mount mounts; do
      [ -n "$dev" ] || continue
      count=$((count + 1))
      names="''${names:+$names, }$mount"
    done < <(list_disks)
    log_output --journal --tag matrix-storage-watch --service storage-watch \
      --command watch --status started \
      --log "watching $count disk(s) every ''${INTERVAL}s: ''${names:-none yet}; low at $WARN_PERCENT% used, almost full at $FAIL_PERCENT%"

    while true; do
      now="$(date +%s)"
      SEEN=()
      while IFS=$'\t' read -r dev fstype mount mounts; do
        [ -n "$dev" ] || continue
        SEEN[$dev]=1
        MOUNT_OF[$dev]="$mount"
        prev="''${LEVEL[$dev]:-}"
        if read_disk "$mount"; then
          level="$(disk_level "$prev")"
        else
          level=unreadable
        fi
        LEVEL[$dev]="$level"

        why=""
        if [ -z "$prev" ]; then
          why=new
        elif [ "$level" != "$prev" ]; then
          why=change
        elif [ "$level" = ok ]; then
          if [ "$REPORT_SECONDS" -gt 0 ] && [ $((now - ''${LAST[$dev]:-0})) -ge "$REPORT_SECONDS" ]; then why=again; fi
        elif [ "$REMIND_SECONDS" -gt 0 ] && [ $((now - ''${LAST[$dev]:-0})) -ge "$REMIND_SECONDS" ]; then
          why=again
        fi
        [ -n "$why" ] || continue
        LAST[$dev]="$now"

        case "$level" in
          ok) status=success ;;
          fail) status=fail ;;
          *) status=warn ;;
        esac
        data="type=$fstype"
        [ "$level" = unreadable ] || data="$(disk_data "$dev" "$fstype" "$mounts")"
        log_disk "$status" "$mount" "$dev" "$data" "$(disk_message "$level" "$why" "$prev")"
      done < <(list_disks)

      # A disk that is no longer mounted is forgotten, so mounting it again
      # logs it again. Not an auto-mounted drive gone idle: it comes and goes
      # with every sync, which is no news, and it is still there.
      for dev in "''${!LEVEL[@]}"; do
        [ -z "''${SEEN[$dev]:-}" ] || continue
        if [ -n "''${MOUNT_OF[$dev]:-}" ] && automount_idle "''${MOUNT_OF[$dev]}"; then
          continue
        fi
        unset 'LEVEL[$dev]' 'LAST[$dev]' 'MOUNT_OF[$dev]'
      done
      sleep "$INTERVAL"
    done
  }

  # --- status ---------------------------------------------------------------------

  cmd_status() {
    local json=0 dev fstype mount mounts level summary state used inodes
    case "''${1:-}" in
      --json) json=1 ;;
      "") : ;;
      *) fail "unknown option for storage-watch status: $1"; return 1 ;;
    esac

    if [ "$json" = 1 ]; then
      while IFS=$'\t' read -r dev fstype mount mounts; do
        [ -n "$dev" ] || continue
        if read_disk "$mount"; then
          level="$(disk_level)"
          summary="$(usage_text)"
        else
          level=unreadable
          summary="did not say how full it is within ''${READ_TIMEOUT}s"
        fi
        disk_of "$dev"
        jq -n -c --arg mount "$mount" --arg device "$dev" --arg disk "$D_DISK" \
          --arg type "$fstype" --arg mounts "$mounts" --arg state "$level" \
          --argjson size "$D_SIZE" --argjson free "$D_FREE" --argjson percent "$D_PCT" \
          --arg inodes "$D_IPCT" --arg summary "$summary" '
          { mount: $mount, device: $device, disk: $disk, type: $type,
            mounts: ($mounts | split(",")), state: $state, size: $size, free: $free,
            percent: $percent, inodes: (if $inodes == "" then null else ($inodes | tonumber) end),
            summary: $summary }'
      done < <(list_disks) | jq -s .
      return 0
    fi

    table_begin "disks: $MATRIX_LOG_HOST"
    table_align l l l r r r r l
    table_columns MOUNT DISK TYPE USED FREE SIZE INODES STATE
    table_empty "no physical disk is mounted"
    while IFS=$'\t' read -r dev fstype mount mounts; do
      [ -n "$dev" ] || continue
      disk_of "$dev"
      if ! read_disk "$mount"; then
        table_row "$mount" "$D_DISK" "$fstype" "-" "-" "-" "-" "$(cell warning "? no answer")"
        continue
      fi
      level="$(disk_level)"
      case "$level" in
        fail) state="$(cell error "● almost full")"; used="$(cell error "$D_PCT%")" ;;
        warn) state="$(cell warning "● low")"; used="$(cell warning "$D_PCT%")" ;;
        *) state="$(cell success "● ok")"; used="$D_PCT%" ;;
      esac
      inodes="-"
      [ -z "$D_IPCT" ] || inodes="$D_IPCT%"
      table_row "$mount" "$D_DISK" "$fstype" "$used" "$(human_bytes "$D_FREE")" \
        "$(human_bytes "$D_SIZE")" "$inodes" "$state"
    done < <(list_disks)
    table_end
    local idle="" target
    while IFS= read -r target; do
      idle="''${idle:+$idle, }$target"
    done < <(idle_drives)
    [ -z "$idle" ] || note "mounted only while used, and idle now: $idle"
    note "low at $WARN_PERCENT% used, almost full at $FAIL_PERCENT% (inodes too); the log: matrix log storage"
  }

  # -h answers after a command too (`storage-watch status -h`), instead of the
  # command running with an argument it does not take.
  if help_wanted "$@"; then help_output "$@"; exit 0; fi

  case "''${1:-}" in
    watch) cmd_watch ;;
    status) shift; cmd_status "$@" ;;
    help) shift; help_output "$@" ;;
    --json) help_output --json ;;
    "") help_output ;;
    *) fail "unknown command: $1"; help_output >&2; exit 1 ;;
  esac
''
