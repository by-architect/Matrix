# A long copy can outlive its original connection. Recheck both ends every
# five seconds. A stricter limit needs a new size estimate on the next run.
# pair_rsync runs in a command substitution, so network_ok's updated limit
# cannot change the parent runner's flags or its age-based cleanup filter.
{ pkgs, skipExit }:
''
  pair_rsync() {
    local original=$MOBILE_LIMIT transfer tick finished status
    ${pkgs.rsync}/bin/rsync "$@" &
    transfer=$!
    while kill -0 "$transfer" 2>/dev/null; do
      sleep 5 &
      tick=$!
      status=0
      wait -n -p finished "$transfer" "$tick" || status=$?
      if [ "''${finished:-}" != "$tick" ]; then
        kill "$tick" 2>/dev/null || true
        wait "$tick" 2>/dev/null || true
        return "$status"
      fi
      if ! network_ok || (( MOBILE_LIMIT > 0 && (original == 0 || MOBILE_LIMIT < original) )); then
        if kill -TERM "$transfer" 2>/dev/null; then
          wait "$transfer" || true
          return ${toString skipExit}
        fi
      fi
    done
    wait "$transfer"
  }
''
