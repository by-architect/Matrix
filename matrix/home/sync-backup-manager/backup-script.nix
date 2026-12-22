# One borg backup run: make an archive, then prune old ones.
# default.nix supplies BACKUP_* from the options. Returns the script text.
{ pauseCheck ? "", powerNetworkCheck ? "", diskSpaceCheck ? "", stopLib ? "", noRetryExit ? 77 }:

''
  # borg wants the passphrase in the environment. An unencrypted repository
  # still needs BORG_PASSPHRASE unset rather than empty, so this only exports
  # when there is something to export.
  if [ -n "''${BACKUP_PASSPHRASE_FILE:-}" ] && [ -r "''${BACKUP_PASSPHRASE_FILE}" ]; then
    BORG_PASSPHRASE="$(cat "$BACKUP_PASSPHRASE_FILE")"
    export BORG_PASSPHRASE
  fi

  # Never prompt. A backup running under systemd has no terminal to answer on,
  # and borg's default is to ask when it meets an unknown repository or a
  # changed host key — which would hang the unit rather than fail it.
  export BORG_RELOCATED_REPO_ACCESS_IS_OK=yes
  export BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=yes

  log() {
    local st="$1"; shift
    local -a alert=()
    case "$st" in success | warn | fail) OUTCOME_LOGGED=1 ;; esac
    # A failure is a popup (log_output --alert), except one folder's inside a
    # run: the run's own summary says how many failed, once.
    if [ "$st" = fail ] && [ "''${IN_ENTRY:-0}" != 1 ]; then alert=(--alert); fi
    log_output --journal --tag matrix-sync-backup-manager \
      --service sync-backup-manager --command borg --status "$st" --name "$BACKUP_NAME" "$@" "''${alert[@]}"
  }

  # The drive checks (drive-lib.nix) log through this. Straight to log_output
  # rather than through `log`: a remount that worked is not the run's
  # outcome, and `log` would count it as one.
  drive_log() {
    local st="$1" text="$2"; shift 2
    log_output --journal --tag matrix-sync-backup-manager \
      --service sync-backup-manager --command borg --status "$st" --name "$BACKUP_NAME" \
      --target "''${BACKUP_REQUIRE_MOUNT:-}" --log "$text" "$@"
  }

  # Set once the repository's drive is broken beyond what a remount fixes.
  # The rest of a loop-tree run is skipped then: every folder would fail on
  # the same dead disk, each with its own record and popup.
  DRIVE_GAVE_UP=0

  # Desktop popups (see notify.enable): a run says it is running only once it
  # has taken 30 seconds, and says it finished when it saved new data (1 MiB
  # or more), had said it was running, or something in it failed. Most hourly
  # runs find little new and stay quiet.
  RUN_LONG=0
  RUN_T0=$SECONDS
  RUN_TIMER=""
  RUN_MARK="''${XDG_RUNTIME_DIR:-/tmp}/sync-backup-manager-$BACKUP_NAME.$$.long"
  start_long_run_timer() {
    RUN_T0=$SECONDS
    (
      sleep 30
      : >"$RUN_MARK"
      log_output --journal --tag matrix-sync-backup-manager --service sync-backup-manager \
        --command borg --status started --name "$BACKUP_NAME" \
        --log "running for 30 seconds" --alert
    ) &
    RUN_TIMER=$!
  }
  stop_long_run_timer() {
    if [ -n "$RUN_TIMER" ]; then
      kill "$RUN_TIMER" 2>/dev/null || true
      wait "$RUN_TIMER" 2>/dev/null || true
      RUN_TIMER=""
    fi
    if [ -e "$RUN_MARK" ]; then
      RUN_LONG=1
      rm -f "$RUN_MARK"
    fi
  }
  # "in 45 seconds", "in 3 minutes": how long this run took.
  run_took() {
    local s=$((SECONDS - RUN_T0))
    if [ "$s" -lt 90 ]; then printf 'in %d seconds' "$s"; else printf 'in %d minutes' $(((s + 30) / 60)); fi
  }

  # One last record for any exit nothing below explained (a command missing
  # from PATH, a `set -e` stop in a helper). Every expected outcome logs its
  # own record and sets OUTCOME_LOGGED, so this only speaks when nothing
  # else did.
  OUTCOME_LOGGED=0
  ${stopLib}
  log_unexplained_exit() {
    local rc=$?
    stop_long_run_timer
    if [ "$rc" -ne 0 ] && [ "$OUTCOME_LOGGED" -eq 0 ]; then
      case "$(stop_reason)" in
        oom) log fail --log "stopped before it finished: this machine ran out of memory, and the kernel's out-of-memory killer ended part of this run. Archives already written are kept; the timer runs it again." ;;
        signal) log warn --log "stopped before it finished: systemd ended it ($STOP_SIGNAL — a shutdown, a rebuild, or the unit was stopped). Archives already written are kept; the timer runs it again." ;;
        *) log fail --log "stopped with exit status $rc before logging a result; the error is in the journal (journalctl --user -t matrix-sync-backup-manager)" ;;
      esac
    fi
  }
  trap log_unexplained_exit EXIT

  # The part of borg's output worth putting in a log record.
  #
  # borg fails in two shapes. An ordinary error is a line or two of plain
  # English — "Failed to create/acquire the lock", "Repository does not
  # exist" — and the last lines are exactly what you want. A crash is a Python
  # traceback followed by a postmortem footer (Platform / Linux / Borg / PID /
  # CWD / sys.argv / SSH_ORIGINAL_COMMAND), and that footer is the LAST thing
  # printed. So tailing the output keeps the footer and throws away the
  # exception that explains the crash, which is how a failed backup came to be
  # recorded as "PID: 2619944  CWD: /home/riley sys.argv: [...]" — a record
  # naming the process that died and nothing about why.
  #
  # So the footer goes first, then the traceback's own indented frame lines,
  # and what is left is the message: the exception line for a crash, borg's
  # own wording for everything else. The full output still reaches the journal
  # separately, for the frames this drops.
  borg_error_summary() {
    local summary
    summary="$(printf '%s' "$1" |
      grep -vE '^(Platform|Linux|Darwin|FreeBSD|Borg|PID|CWD|sys\.argv|SSH_ORIGINAL_COMMAND)[: ]' |
      grep -vE '^Traceback \(most recent call last\):' |
      grep -vE '^[[:space:]]' |
      grep -vE '^$' |
      tail -3 |
      tr '\n' ' ')"
    # Nothing survived the filters — better the raw footer than an empty
    # record that says a backup failed and nothing else.
    if [ -z "''${summary// /}" ]; then
      summary="$(printf '%s' "$1" | tail -3 | tr '\n' ' ')"
    fi
    printf '%s' "$summary"
  }

  # A repository that already exists, decided without taking a lock.
  #
  # `borg list` was the probe here, and it was the wrong one: listing acquires
  # the repository lock, so it fails whenever the repo is busy or carrying a
  # stale lock from a killed run — and every one of those failures was read as
  # "no repository yet" and turned into an init attempt that reported
  # "could not initialise: A repository already exists". The message named the
  # one thing that was not wrong.
  #
  # A borg repository is a directory with a `config` file in it, which is
  # answerable with a stat and no lock at all. Remote repositories have no
  # local path to look at, so those still ask borg.
  repo_exists() {
    case "$BACKUP_REPOSITORY" in
      *://*) borg list "$BACKUP_REPOSITORY" >/dev/null 2>&1 ;;
      *) [ -f "$BACKUP_REPOSITORY/config" ] ;;
    esac
  }

  # Release a lock left behind by a run that was killed.
  #
  # Only when it is provably stale: the lock records the host and pid that took
  # it, so a lock held by this host by a pid that no longer exists cannot
  # belong to anything still running. Any other lock — another host, or a live
  # process — is left alone and reported, because breaking a lock a running
  # borg still holds is how a repository gets corrupted.
  # Is the lock in this roster directory provably stale?
  lock_is_stale() {
    local roster="$1" host pid holder
    [ -d "$roster" ] || return 1

    # A glob rather than ls: shellcheck is right that parsing ls is fragile,
    # and the lock entries are plain files in a directory borg owns.
    local entries=("$roster"/*)
    holder="$(basename "''${entries[0]}")"
    [ -e "''${entries[0]}" ] && [ -n "$holder" ] || return 1

    # Entries are named <host>@<id>.<pid>-<tid>.
    host="''${holder%%@*}"
    pid="''${holder##*.}"
    pid="''${pid%%-*}"

    # uname -n, not hostname(1): coreutils is what the runner has on PATH.
    [ "$host" = "$(uname -n)" ] || return 1
    [ -n "$pid" ] && [ -z "''${pid//[0-9]/}" ] || return 1
    kill -0 "$pid" 2>/dev/null && return 1
    return 0
  }

  # Where borg keeps its local cache for this repository. The cache directory
  # is named after the repository id, which borg records in the repository's
  # own config file. Parsed with read rather than grep because the runner's
  # PATH is exactly its runtimeInputs and grep is not among them.
  cache_dir() {
    local id="" line
    [ -r "$BACKUP_REPOSITORY/config" ] || return 1
    while IFS= read -r line; do
      case "$line" in
        id\ =\ *) id="''${line#id = }" ;;
        id=*)     id="''${line#id=}" ;;
      esac
    done < "$BACKUP_REPOSITORY/config"
    # A repository id is 64 hex digits. Anything else is no cache folder of
    # borg's, and repair_broken_cache deletes what this names.
    [ "''${#id}" -eq 64 ] || return 1
    case "$id" in *[!0-9a-f]*) return 1 ;; esac
    # The same lookup borg makes: BORG_CACHE_DIR, else BORG_BASE_DIR/.cache
    # (which wins over XDG_CACHE_HOME), else XDG_CACHE_HOME, else ~/.cache;
    # then /borg. Ignoring XDG_CACHE_HOME looked for a stale cache lock in a
    # folder borg was not using.
    local home="''${XDG_CACHE_HOME:-''${HOME:-/root}/.cache}"
    if [ -n "''${BORG_BASE_DIR:-}" ]; then home="$BORG_BASE_DIR/.cache"; fi
    printf '%s/%s' "''${BORG_CACHE_DIR:-$home/borg}" "$id"
  }
  cache_roster() {
    local dir
    dir="$(cache_dir)" || return 1
    printf '%s/lock.exclusive' "$dir"
  }

  # Release a lock left behind by a run that was killed.
  #
  # Only when it is provably stale: the lock records the host and pid that took
  # it, so a lock held by this host by a pid that no longer exists cannot
  # belong to anything still running. Any other lock — another host, or a live
  # process — is left alone and reported, because breaking a lock a running
  # borg still holds is how a repository gets corrupted.
  #
  # BOTH of borg's locks are checked. It takes one on the repository and one
  # on the local cache it keeps for that repository, and they go stale
  # independently: a run killed while its drive disappeared leaves the cache
  # lock behind with the repository lock clean. This used to look only at the
  # repository, find nothing to break, and let every later `borg create` time
  # out on the cache lock instead — once per subdirectory, on every run,
  # indefinitely.
  break_stale_lock() {
    local roster cache stale=0
    cache="$(cache_roster || true)"

    for roster in "$BACKUP_REPOSITORY/lock.exclusive" "$cache"; do
      [ -n "$roster" ] || continue
      if lock_is_stale "$roster"; then
        log warn --log "clearing a stale borg lock at $roster"
        stale=1
      fi
    done

    [ "$stale" -eq 1 ] || return 1
    # Breaks the repository and cache locks together, which is what we want
    # however only one of them turned out to be stale.
    borg break-lock "$BACKUP_REPOSITORY" >/dev/null 2>&1
  }

  # Throw away a local cache borg cannot open, so borg builds it again.
  #
  # borg keeps a copy of its cache files in txn.active while a run changes
  # them, and every later run first copies them back (a rollback). On mjolnir
  # an unclean stop around 2026-11-07, with the system disk almost full, left
  # that folder empty. Every `borg create` then crashed in the rollback
  # ("FileNotFoundError: …/txn.active/config"), left its own lock behind for
  # the next run to clear, and mjolnir-appdata-serverdata failed all 18 of
  # its folders every hour, plus three quick retries, for two days. borg's
  # own "Discarding … corrupted cache" does not touch txn.active, so it never
  # got past that.
  #
  # The cache is only a local index of what the repository holds: deleting it
  # loses nothing, and the next `borg create` rebuilds it from the repository
  # (slower that once). The repository and its archives are not touched.
  # Returns 0 when it deleted a broken cache, 1 when the cache was fine (or
  # there is none), 2 when it was broken and could not be deleted.
  repair_broken_cache() {
    local dir txn missing="" f out
    dir="$(cache_dir || true)"
    [ -n "$dir" ] || return 1
    txn="$dir/txn.active"
    [ -d "$txn" ] || return 1
    for f in config chunks; do
      [ -e "$txn/$f" ] || missing="$missing $f"
    done
    [ -n "$missing" ] || return 1

    log warn --log "borg's local cache for this repository is broken ($txn is missing:$missing — a run was cut off there), so every backup crashed; deleting the cache so borg rebuilds it from the repository. The backups themselves are untouched."
    # borg's own way first; it only removes the cache folder. Then by hand,
    # for when borg cannot get that far (its lock, the repository away).
    if out="$(borg delete --cache-only --keep-security-info "$BACKUP_REPOSITORY" 2>&1)" && [ ! -e "$txn" ]; then
      return 0
    fi
    [ -z "$out" ] || echo "$out" >&2
    if rm -rf -- "$dir" && [ ! -e "$dir" ]; then
      return 0
    fi
    log fail --log "could not delete the broken borg cache at $dir; remove that folder by hand and the next run rebuilds it"
    return 2
  }

  # Paused by `matrix sync pause` (sync-pause-helper.nix): nothing at all, not
  # even the drive check below.
  ${pauseCheck}

  # A repository on removable storage must not be silently recreated on the
  # root filesystem when that storage is absent. repo_exists only tests for
  # $REPO/config, so an unmounted target looks exactly like a first run: the
  # mkdir below succeeds against the bare mountpoint, borg init makes a new
  # empty repository on the system disk, and the next run copies the whole
  # source into it. That fills the root filesystem and leaves the real
  # backups untouched on a drive nobody noticed was missing.
  #
  # Mounted is not enough either: a USB disk whose link dropped stays mounted
  # and fails every read and write. drive_guard (drive-lib.nix) probes it,
  # and remounts it through the root helper when this host has one.
  if [ -n "''${BACKUP_REQUIRE_MOUNT:-}" ]; then
    DRIVE_RC=0
    drive_guard "$BACKUP_REQUIRE_MOUNT" || DRIVE_RC=$?
    case "$DRIVE_RC" in
      0) : ;;
      1)
        log fail --log "$BACKUP_REQUIRE_MOUNT is not mounted — refusing to back up to $BACKUP_REPOSITORY, which would land on the root filesystem instead of the intended drive"
        exit 1
        ;;
      *)
        log fail --log "stopped: $BACKUP_REQUIRE_MOUNT does not work ($DRIVE_FAULT) and $DRIVE_TRIES_USED remount(s) did not bring it back. Nothing was backed up; the timer tries again at the next interval."
        exit "$DRIVE_FAULT_EXIT"
        ;;
    esac
  fi

  # This host's own battery/network policy — see mkBatteryCheck and mkNetworkCheck in
  # default.nix. Empty for a host with no battery and no metered network.
  ${powerNetworkCheck}

  # Disk space floor — see mkDiskSpaceCheck in default.nix. Unlike the
  # checks above, this one is a real failure (exit 1), not a routine skip.
  ${diskSpaceCheck}

  # Initialise on first run rather than making the operator do it by hand, so
  # enabling a backup in the module is genuinely all that is required.
  if ! repo_exists; then
    # borg refuses with "the parent path of the repo directory does not
    # exist" rather than creating it, so a brand new backup target fails on
    # its very first run until someone makes the directory by hand. Only for
    # local repositories — for ssh:// the path is remote and dirname of a URL
    # is meaningless.
    case "$BACKUP_REPOSITORY" in
      *://*) : ;;
      *)
        if ! mkdir -p "$(dirname "$BACKUP_REPOSITORY")" 2>&1; then
          log fail --log "could not create $(dirname "$BACKUP_REPOSITORY")"
          exit 1
        fi
        ;;
    esac

    log started --log "initialising repository at $BACKUP_REPOSITORY"
    # Keep borg's own message: it says which path or permission was the
    # problem, which "could not initialise" on its own never did.
    if ! INIT_OUT="$(borg init --encryption="$BACKUP_ENCRYPTION" "$BACKUP_REPOSITORY" 2>&1)"; then
      # "already exists" is not a failure, whatever led us here: the
      # repository is present and the run can continue against it.
      case "$INIT_OUT" in
        *"already exists"*)
          log warn --log "repository at $BACKUP_REPOSITORY already existed; continuing"
          ;;
        *)
          log fail --log "could not initialise $BACKUP_REPOSITORY: $(borg_error_summary "$INIT_OUT")"
          exit 1
          ;;
      esac
    fi
  fi

  # A lock from a killed run would otherwise fail every future run with a
  # message about locking rather than about the backup.
  break_stale_lock || true
  # A cache a cut-off run left half-written (repair_broken_cache).
  # One that cannot be deleted fails every folder the same way, so the run
  # stops here and is not retried before the timer.
  CACHE_REPAIRED=0
  CACHE_RC=0
  repair_broken_cache || CACHE_RC=$?
  case "$CACHE_RC" in
    0) CACHE_REPAIRED=1 ;;
    2) exit ${toString noRetryExit} ;;
  esac

# A source that has vanished is not something to archive: backing up nothing
# would push an empty archive into the repository and, once prune caught up,
# lose the real one. Restore the newest archive instead — the repository is
# what is left.
restore_missing_source() {
  local newest
  # `|| true`: a repository borg cannot list (locked, unreadable) used to end
  # the run here under `set -e`, before either message below was logged.
  newest="$(borg list --short --last 1 "$BACKUP_REPOSITORY" 2>/dev/null | tail -1 || true)"

  if [ -z "$newest" ]; then
    log warn --log "source $BACKUP_SOURCE is missing and the repository has no archive to restore from"
    return 1
  fi

  log started --source "$BACKUP_REPOSITORY::$newest" --target "$BACKUP_SOURCE" \
    --log "source is missing; restoring the newest archive"

  if ( cd / && borg extract "$BACKUP_REPOSITORY::$newest" ); then
    log success --source "$BACKUP_REPOSITORY::$newest" --target "$BACKUP_SOURCE" \
      --log "restored a missing source"
    return 0
  fi

  log fail --source "$BACKUP_REPOSITORY::$newest" --target "$BACKUP_SOURCE" \
    --log "source is missing and it could not be restored"
  return 1
}

# Every archive this run should produce, then produce them.
run_backup() {
  local STAMP entry PREFIX ARCHIVE FAILED
  if [ ! -e "$BACKUP_SOURCE" ]; then
    restore_missing_source
    return $?
  fi

  STAMP="$(date +%Y-%m-%dT%H:%M:%S)"

  local -a ENTRIES=()

  # loop-tree: one archive per entry directly under the source, hidden ones
  # included, rather than a single archive of the whole tree.
  #
  # They share one repository, so deduplication still works across all of them
  # and prune keeps N of each — the entry name is the archive prefix, and
  # `borg prune --glob-archives` groups on it.
  #
  # Worth it when the entries are independent: restoring one project should
  # not mean extracting every project.
  if [ "''${BACKUP_LOOP_TREE:-0}" = 1 ]; then
    # dotglob for hidden entries, nullglob so an empty source is not a literal
    # "*" — both are what "every entry under this path" plainly means.
    shopt -s dotglob nullglob
    for entry in "$BACKUP_SOURCE"/*; do
      ENTRIES+=("$entry")
    done
    shopt -u dotglob nullglob

    if [ "''${#ENTRIES[@]}" -eq 0 ]; then
      log warn --log "loop-tree: nothing under $BACKUP_SOURCE to back up"
      return 0
    fi
  else
    ENTRIES=("$BACKUP_SOURCE")
  fi

  FAILED=0
  DONE=0
  RUN_NEW=0
  RUN_WARNED=0
  start_long_run_timer
  for entry in "''${ENTRIES[@]}"; do
    if [ "''${BACKUP_LOOP_TREE:-0}" = 1 ]; then
      # Archive names cannot contain a slash, and the prefix is what prune
      # groups on, so each entry gets its own basename as its prefix.
      PREFIX="$BACKUP_NAME-$(basename "$entry")"
    else
      PREFIX="$BACKUP_NAME"
    fi
    ARCHIVE="$PREFIX-$STAMP"
    IN_ENTRY=1
    DONE=$((DONE + 1))
    backup_one "$entry" "$ARCHIVE" "$PREFIX" || FAILED=$((FAILED + 1))
    IN_ENTRY=0
    # A dead drive fails every folder after this one the same way.
    [ "$DRIVE_GAVE_UP" = 1 ] && break
  done
  stop_long_run_timer

  # One summary for the whole run, after the per-folder records.
  local count="''${#ENTRIES[@]}" what summary status=success
  what="$count folder(s)"
  if [ "$count" -eq 1 ]; then what="1 folder"; fi
  summary="$(human_bytes "$RUN_NEW") new, $(run_took)"
  if [ "$DRIVE_GAVE_UP" = 1 ]; then
    status=fail
    summary="stopped: $BACKUP_REQUIRE_MOUNT stopped working and remounting did not help; $FAILED of $what failed, $((count - DONE)) not tried, $summary"
  elif [ "$FAILED" -gt 0 ]; then
    status=fail
    summary="$FAILED of $what failed, $summary"
  elif [ "$RUN_WARNED" -gt 0 ]; then
    status=warn
    summary="$what, $summary, $RUN_WARNED with warnings"
  else
    summary="$what, $summary"
  fi
  if [ "$FAILED" -gt 0 ] || [ "$RUN_LONG" = 1 ] || [ "$RUN_NEW" -ge 1048576 ]; then
    log "$status" --log "$summary" --alert
  else
    log "$status" --log "$summary"
  fi

  # Not restarted by systemd (RestartPreventExitStatus): a disk that three
  # remounts could not bring back is not fixed by trying again in a minute.
  [ "$DRIVE_GAVE_UP" = 1 ] && exit "$DRIVE_FAULT_EXIT"
  [ "$FAILED" -eq 0 ] || return 1
  return 0
}

# One archive: create it, then prune that prefix.
backup_one() {
  local BACKUP_SOURCE="$1" ARCHIVE="$2" PREFIX="$3"

  log started --source "$BACKUP_SOURCE" --target "$BACKUP_REPOSITORY::$ARCHIVE"

  # A loop only for the drive: when borg fails because the repository's
  # drive dropped (drive_check_output), the drive is remounted and the same
  # archive is tried again. Any other failure ends the loop at once.
  while :; do
    # --json gives a parseable summary instead of scraping human output.
    # Arrays rather than a split string: an exclude pattern can contain a
    # space, and word-splitting a variable would quietly break it into two
    # flags.
    OUT="$(borg create --json --compression "$BACKUP_COMPRESSION" \
      "''${BACKUP_EXCLUDES[@]}" \
      "$BACKUP_REPOSITORY::$ARCHIVE" "$BACKUP_SOURCE" 2>&1)"
    STATUS=$?

    # borg's exit codes: 0 success, 1 warning, 2 error, 128+N killed by
    # signal N. A warning means the archive WAS written — typically a file
    # that changed, vanished or could not be read while borg went through the
    # tree (a cache file deleted mid-run). Counting it as a failure retried a
    # backup that had worked and skipped the prune every time. It is a
    # success with a warning now: say what borg warned about, then prune as
    # usual. 100-127 are the same warnings, itemised, under
    # BORG_EXIT_CODES=modern (borg 1.4, and the default from 2.0).
    case "$STATUS" in
      0 | 1 | 10[0-9] | 11[0-9] | 12[0-7]) break ;;
    esac

    # The full output goes to the journal first, frames and all — the record
    # below carries only the message borg_error_summary picks out, and a
    # traceback's frames are occasionally what you need.
    echo "$OUT" >&2

    if [ -n "''${BACKUP_REQUIRE_MOUNT:-}" ] && drive_check_output "$BACKUP_REQUIRE_MOUNT" "$OUT"; then
      drive_log fail "borg stopped on a drive error: $DRIVE_FAULT" --alert
      if drive_recover "$BACKUP_REQUIRE_MOUNT"; then
        # The run that died may have left its lock behind on the drive.
        break_stale_lock || true
        log started --source "$BACKUP_SOURCE" --target "$BACKUP_REPOSITORY::$ARCHIVE" \
          --log "trying again after the remount"
        continue
      fi
      DRIVE_GAVE_UP=1
      log fail --log "borg exited $STATUS on a drive error, and $DRIVE_TRIES_USED remount(s) of $BACKUP_REQUIRE_MOUNT did not fix it: $(borg_error_summary "$OUT")"
      return 1
    fi

    # The cache broke during this run (a borg before this one was killed in
    # the middle): repaired once per run, then this folder goes again. The
    # crashed borg left its lock behind, which goes first.
    if [ "$CACHE_REPAIRED" = 0 ]; then
      case "$OUT" in
        *txn.active*)
          break_stale_lock || true
          if repair_broken_cache; then
            CACHE_REPAIRED=1
            continue
          fi
          ;;
      esac
    fi

    # borg's own message is the useful part; it says which path or
    # permission was the problem, which a status code never would. The
    # status goes in too — it is how a crash is told from an error at a
    # glance.
    log fail --log "borg exited $STATUS: $(borg_error_summary "$OUT")"
    return 1
  done

  # stdout and stderr share OUT. borg prints its warnings as it goes and the
  # --json summary last, starting with a line that is just "{", so split
  # there: the summary for the numbers, what came before it for the warning.
  JSON="$(printf '%s\n' "$OUT" | awk '/^\{/ { j = 1 } j')"
  NOTES="$(printf '%s\n' "$OUT" | awk '/^\{/ { exit } { print }')"

  ORIGINAL="$(printf '%s' "$JSON" | jq -r '.archive.stats.original_size // 0' 2>/dev/null || echo 0)"
  DEDUP="$(printf '%s' "$JSON" | jq -r '.archive.stats.deduplicated_size // 0' 2>/dev/null || echo 0)"
  NFILES="$(printf '%s' "$JSON" | jq -r '.archive.stats.nfiles // 0' 2>/dev/null || echo 0)"
  # Added up for the run's summary (run_backup). Digits only, so a stray
  # value can never break the arithmetic.
  case "''${DEDUP:-}" in
    "" | *[!0-9]*) : ;;
    *) RUN_NEW=$((''${RUN_NEW:-0} + DEDUP)) ;;
  esac
  if [ "$STATUS" -ne 0 ]; then RUN_WARNED=$((''${RUN_WARNED:-0} + 1)); fi

  if [ "$STATUS" -eq 0 ]; then
    log success \
      --source "$BACKUP_SOURCE" \
      --target "$BACKUP_REPOSITORY::$ARCHIVE" \
      --total "$NFILES" \
      --size "$ORIGINAL" \
      --log "$(human_bytes "''${DEDUP:-0}") new"
  else
    echo "$OUT" >&2
    log warn \
      --source "$BACKUP_SOURCE" \
      --target "$BACKUP_REPOSITORY::$ARCHIVE" \
      --total "$NFILES" \
      --size "$ORIGINAL" \
      --log "$(human_bytes "''${DEDUP:-0}") new; archive written, but borg exited $STATUS with a warning: $(borg_error_summary "$NOTES")"
  fi

  # Pruning is part of the run, not a separate unit: a repository that is
  # never pruned grows without bound, and a prune that runs independently can
  # drift out of step with the backup it is supposed to trim.
  if [ "''${#BACKUP_PRUNE[@]}" -gt 0 ]; then
    # Prune this prefix only. With loop-tree that keeps N of each entry rather
    # than N across the repository, which would drop whole entries.
    if PRUNE_OUT="$(borg prune --glob-archives "$PREFIX-*" \
      "''${BACKUP_PRUNE[@]}" "$BACKUP_REPOSITORY" 2>&1)"; then
      log started --log "pruned $PREFIX to ''${BACKUP_PRUNE[*]}"
    else
      # A failed prune is worth knowing about but does not invalidate the
      # archive that was just written, so the run still counts as a success.
      log warn --log "prune failed: $(borg_error_summary "$PRUNE_OUT")"
    fi
  fi

  return 0
}

run_backup
''
