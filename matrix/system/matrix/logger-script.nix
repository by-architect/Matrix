# logger-script — the shell behind matrix-logger (./default.nix).
#
# Follows each chosen journal log and appends its records, as JSON lines, to
# that target's file. Returns the script text.
{ ... }:

''
  # One follower per configured target. Each one tails that unit's journal and
  # appends to its own file; the whole set is supervised by this parent, which
  # exits (and lets systemd restart it) if any follower dies.
  #
  # Everything this writes is a COPY. The journal remains the source of truth —
  # nothing here is the only record of anything, so a lost or rotated file
  # costs nothing but convenience.
  #
  # Files hold JSON, one record per line, in the shape log_output writes. That
  # is what makes a persisted target readable with `matrix log <name>` exactly
  # as a live journal kind is: the reader does not care which it got.
  #
  # It is also why this reads `-o json` and projects, rather than `-o cat`.
  # `-o cat` yields the rendered MESSAGE and nothing else, so every field the
  # entry carried as a MATRIX_* key — status, source, target, size — was
  # already flattened into a string by the time it reached the file, leaving
  # nothing to query and nothing to re-colour at read time.

  declare -a FOLLOWER_PIDS=()

  cleanup() {
    local pid
    for pid in "''${FOLLOWER_PIDS[@]}"; do
      kill "$pid" 2>/dev/null || true
    done
  }
  trap cleanup EXIT
  # Stopping is not failing. The TERM trap used to run cleanup and return,
  # so the script went on past `wait -n` and logged "a follower exited
  # unexpectedly" at every shutdown; exiting runs cleanup through EXIT.
  trap 'exit 0' INT TERM

  # Roll a file over once it passes the size limit, keeping one previous
  # generation. Deliberately simple: journald already does real retention, and
  # a second full implementation of it here would be a liability.
  rotate_if_needed() {
    local file="$1" max="$2" size
    [ -f "$file" ] || return 0
    size="$(stat -c %s "$file" 2>/dev/null || echo 0)"
    if [ "$size" -gt "$max" ]; then
      mv -f "$file" "$file.1" 2>/dev/null || true
      : > "$file"
    fi
  }

  follow() {
    local name="$1" selector="$2" file="$3" max="$4"
    local warned=0

    if ! mkdir -p "$(dirname "$file")" 2>/dev/null || ! touch "$file" 2>/dev/null; then
      fail "matrix-logger: cannot write $file"
      return 1
    fi

    # journalctl exits non-zero when a unit glob matches nothing yet ("Failed
    # to add filter for units: No data available"), which is the normal state
    # on a host where those units have not started or logged. That must not
    # take the follower down, or the whole service crash-loops on a host that
    # simply is not running rsync yet — so retry instead of exiting, and the
    # unit gets picked up whenever it first appears.
    while true; do
      # -o json, projected to the canonical record. -n 0 starts from now: on
      # reconnect we resume rather than re-appending history that is already in
      # the file. No --user: this runs as a system service and reads user and
      # system units alike.
      #
      # log_json_projection is defined in printer-helper-lib and is the same
      # function `matrix log --json` uses, so a record read out of a file and a
      # record read live off the journal are byte-identical.
      # shellcheck disable=SC2086
      if journalctl -f -n 0 -o json --no-pager $selector 2>/dev/null |
        while IFS= read -r line; do
          [ -n "$line" ] || continue
          record="$(printf '%s' "$line" | log_json_projection 2>/dev/null)"
          # A journald record with nothing of ours in it projects to an empty
          # result. Skipping it keeps the file free of the metadata-only
          # entries that would otherwise render as blank lines.
          [ -n "$record" ] || continue
          warned=0
          # Docker calls everything a container writes to stderr an error. A
          # target that asks for errors skips the lines that say they are not.
          case "$selector" in
            *"-p err"*) case "$record" in *'"status":"success"'*) continue ;; esac ;;
          esac
          rotate_if_needed "$file" "$max"
          printf '%s\n' "$record" >> "$file"
        done
      then
        : # journalctl ended cleanly (journal rotated, say) — just reconnect
      elif [ "$warned" -eq 0 ]; then
        # Say it once per outage, not once per retry, so a host that never
        # runs these units does not fill its own journal with this.
        log_output --journal --tag matrix-logger --service logger --command journalctl \
          --status warn --name "$name" --data "$selector" \
          --log "no journal entries match yet; retrying"
        warned=1
      fi
      sleep "$LOGGER_RETRY_SECONDS"
    done
  }

  main() {
    local count i name selector file

    case "''${1:-}" in
      -h | --help) help_output; return 0 ;;
      --json) help_output --json; return 0 ;;
      "") : ;;
      *) fail "matrix-logger takes no arguments"; return 1 ;;
    esac

    count="$(jq '.targets | length' "$LOGGER_CONFIG")"

    if [ "$count" -eq 0 ]; then
      note "matrix-logger: no targets configured in $LOGGER_CONFIG; nothing to do."
      # Not an error — a host may legitimately persist nothing. Sleep rather
      # than exit, so systemd does not treat this as a crash loop.
      exec sleep infinity
    fi

    for i in $(seq 0 $((count - 1))); do
      name="$(jq -r ".targets[$i].name" "$LOGGER_CONFIG")"
      selector="$(jq -r ".targets[$i].selector" "$LOGGER_CONFIG")"
      # Resolved in Nix, so the default (<directory>/<name>.json) is expressed
      # in exactly one place — see loggerConfig in default.nix. LOGGER_DIR is
      # still honoured for a target with no path of its own, which is what the
      # _OVERRIDE form needs to point a whole test run somewhere else.
      file="$(jq -r ".targets[$i].path // \"\"" "$LOGGER_CONFIG")"
      [ -n "$file" ] || file="$LOGGER_DIR/$name.json"

      log_output --journal --tag matrix-logger --service logger --command journalctl --status started --name "$name" \
        --target "$file" --data "$selector"

      follow "$name" "$selector" "$file" "$LOGGER_MAX_BYTES" &
      FOLLOWER_PIDS+=("$!")
    done

    # Followers retry internally and are not supposed to return, so getting
    # here at all means something is genuinely wrong. `|| true` because
    # writeShellApplication runs under `set -e`, where a non-zero `wait -n`
    # would exit before the message below could explain why.
    wait -n || true
    # At a shutdown or restart systemd sends TERM to the followers and this
    # script together, and a follower can win: give this script's own TERM a
    # moment to arrive (its trap exits quietly) before calling it a failure.
    sleep 2
    log_output --journal --tag matrix-logger --service logger --command journalctl \
      --status fail --log "a follower exited unexpectedly; restarting"
    exit 1
  }

  main "$@"
''
