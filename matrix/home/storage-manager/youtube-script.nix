# youtube-script — the YouTube part of `sm music`: search and download with
# yt-dlp. It is the fallback source, since Deezer gives real tags and lossless
# files. No account or key is needed.
# Returns bash functions; default.nix adds them to `sm` (extraLibs).
{ ... }:

''

  # --- search -----------------------------------------------------------------

  # A `ytsearch` for the query, as yt-dlp's flat JSON.
  #
  # --flat-playlist keeps this to one request for the whole result page: the
  # per-video extraction that would otherwise run is worth several seconds a
  # result and tells us nothing the search page did not already have.
  sm_yt_search() {
    local query="$1" limit="$2"
    yt-dlp --no-warnings --quiet --flat-playlist --dump-single-json \
      --extractor-args "youtube:player_client=$SM_YT_CLIENTS" \
      "ytsearch''${limit}:$query" 2>/dev/null || printf '%s' '{"entries":[]}'
  }

  # --- download ---------------------------------------------------------------

  # Fetch one video's audio into `dir`. Prints the resulting path.
  #
  # player_client is a configured list rather than yt-dlp's default because the
  # default is a moving target: YouTube breaks one client at a time, and when
  # it does, every download here fails with HTTP 403 until yt-dlp catches up.
  # Naming the clients in a Nix option means that outage is a one-line config
  # change instead of a wait for a package bump. yt-dlp tries them in order.
  #
  # No --embed-metadata: it writes the video *description* into the comment
  # tag, which for a music upload is the full lyrics plus a page of promo
  # links. The tags this tool wants are written by sm_yt_tag below, from fields
  # it actually understands.
  sm_yt_fetch() {
    local link="$1" dir="$2" log="$3"

    if ! yt-dlp --no-warnings --quiet --no-playlist \
         --extractor-args "youtube:player_client=$SM_YT_CLIENTS" \
         --format 'bestaudio/best' \
         --extract-audio --audio-format "$SM_YT_FORMAT" --audio-quality 0 \
         --output "$dir/%(id)s.%(ext)s" \
         -- "$link" > "$log" 2>&1 < /dev/null; then
      return 1
    fi

    find "$dir" -type f \( "''${SM_FIND_ARGS[@]}" \) 2>/dev/null | head -1
  }

  # Rename a download to the library's convention, "%artist% - %title%.ext".
  #
  # yt-dlp names by video id, which is unambiguous and unreadable. Everything
  # else in the tree follows deemix's template, and the filesystem scan — the
  # reader used when MPD is not answering — parses that shape to recover the
  # artist and title. A file called "secey7pbt4I.opus" would read back as a
  # track called "secey7pbt4I".
  sm_yt_rename() {
    local file="$1" artist="$2" title="$3"
    local dir="''${file%/*}" ext="''${file##*.}" name

    name="$(sm_sanitize "$artist - $title")"
    [ -n "$name" ] || return 0
    [ "$dir/$name.$ext" = "$file" ] && return 0
    mv -f -- "$file" "$dir/$name.$ext" 2>/dev/null || true
  }

  # Write the tags this tool decided on into a downloaded file.
  #
  # A remux, not a re-encode: -c copy moves the audio stream across untouched,
  # so this costs a file copy and loses nothing. The values come from the
  # search row, where the "Artist - Title" split already happened in one place
  # that both the library match and this agree on — so a track filed from
  # YouTube lands under the same artist the search said it would.
  sm_yt_tag() {
    local file="$1" artist="$2" title="$3" album="$4" link="$5"
    local ext="''${file##*.}" tmp

    tmp="''${file%.*}.tagged.$ext"
    if ffmpeg -v quiet -y -i "$file" -c copy \
        -metadata artist="$artist" \
        -metadata album_artist="$artist" \
        -metadata title="$title" \
        -metadata album="$album" \
        -metadata comment="$link" \
        "$tmp" 2>/dev/null; then
      mv -f "$tmp" "$file"
    else
      # An untaggable container is not worth failing the install over — the
      # file is fine, and placement falls back to the search row's own artist.
      rm -f "$tmp"
      return 1
    fi
  }
''
