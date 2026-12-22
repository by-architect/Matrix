# fct-torrent — download a magnet link, .torrent file or metalink with
# aria2c, with live progress and one log record.
# Returns the script text; download.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-torrent — download a magnet link, a .torrent file, or a metalink.
  #
  #   fct-torrent <magnet:...|file.torrent|https://.../x.torrent> [target-dir]
  #
  # Torrents are the one case in fct where the replacement is unambiguously
  # better than what it replaces: curl and wget cannot speak BitTorrent at all,
  # and aria2c can. fct-curl and fct-wget both hand magnet links and .torrent
  # URLs straight here in spirit — they build the same aria2c invocation — so
  # `curl <magnet>` does something useful instead of failing.
  #
  # Seeding stops as soon as the download completes (--seed-time=0). Pass
  # --seed <minutes> to keep sharing for a while instead.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="torrent"

  SEED_TIME=0
  declare -a REST=()

  while [ $# -gt 0 ]; do
    case "$1" in
      --seed)
        shift
        if [ $# -eq 0 ]; then
          printf 'fct-torrent: --seed needs a number of minutes\n' >&2
          exit 1
        fi
        SEED_TIME="$1"
        ;;
      --seed=*) SEED_TIME="''${1#--seed=}" ;;
      -h | --help)
        cat <<'EOF'
  fct-torrent: download a magnet link or .torrent with aria2c

    fct-torrent <magnet:...|file.torrent|url> [target-dir]
    fct-torrent --seed <minutes> <magnet:...> [target-dir]
  EOF
        exit 0
        ;;
      *) REST+=("$1") ;;
    esac
    shift
  done

  if [ "''${#REST[@]}" -eq 0 ]; then
    printf 'Usage: fct-torrent <magnet:...|file.torrent|url> [target-dir]\n' >&2
    exit 1
  fi

  SOURCE="''${REST[0]}"
  DEST="''${REST[1]:-$PWD}"

  declare -a ARIA=()
  while IFS= read -r line; do ARIA+=("$line"); done < <(fct_aria_common)
  ARIA+=(
    "--seed-time=$SEED_TIME"
    "--bt-save-metadata=true"
    "--follow-torrent=mem"
    "--dir=$DEST"
  )

  if fct_is_dry_run; then
    fct_dry_translated aria2c "''${ARIA[@]}" "$SOURCE"
  fi

  fct_begin torrent "$SOURCE" "$DEST"

  set +e
  fct_run_aria2 "''${ARIA[@]}" "$SOURCE"
  RC=$?
  set -e

  if [ "$RC" -eq 0 ]; then
    fct_finish_ok
  else
    fct_finish_fail "Downloading the torrent $SOURCE into $DEST failed; aria2c exited $RC."
  fi
  exit "$RC"
''
