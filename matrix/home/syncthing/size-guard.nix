# Syncthing can pause a folder, but has no per-file size filter. Check the
# bytes still needed here and by each peer. A paused folder has no running
# index, so remember only our own pauses until the mobile limit goes away.
{ apiUrl }:
''
  check_folders() {
    local marker folder peer folders peers bytes pending
    local -a peer_ids
    if [ "$NETWORK_POLICY" = free ]; then
      for marker in "$size_state"/folder-*; do
        [ -f "$marker" ] || continue
        folder=''${marker##*/folder-}
        if st -X PATCH --json '{"paused":false}' ${apiUrl "/rest/config/folders/"}"$folder" >/dev/null; then
          rm -f "$marker"
          echo "Resumed $folder on an unrestricted connection"
        fi
      done
      return 0
    fi

    # Folder IDs are URL encoded for the REST path and the marker filename.
    # Query this device explicitly, even if the peers list omits it.
    folders="$(st ${apiUrl "/rest/config/folders"})" || return 1
    folders="$(jq -r --arg me "$me" '
      .[] | select(.paused != true) |
      [(.id | @uri), ([.devices[].deviceID | select(. != $me)] | join(" "))] | @tsv' <<< "$folders")" || return 1
    while IFS=$'\t' read -r folder peers; do
      [ -n "$folder" ] || continue
      pending=0
      read -ra peer_ids <<< "$peers"
      for peer in "$me" "''${peer_ids[@]}"; do
        bytes="$(st ${apiUrl "/rest/db/completion"}"?folder=$folder&device=$peer" |
          jq -er '.needBytes | numbers')" || return 1
        pending=$((pending + bytes))
        if (( pending > NETWORK_POLICY )); then
          marker="$size_state/folder-$folder"
          mkdir -p "$size_state" && touch "$marker" || return 1
          st -X PATCH --json '{"paused":true}' ${apiUrl "/rest/config/folders/"}"$folder" >/dev/null || return 1
          echo "Paused $folder with at least $pending bytes pending, over the mobile limit of $NETWORK_POLICY"
          break
        fi
      done
    done <<< "$folders"
  }
''
