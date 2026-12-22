# music-jq — the jq programs behind `sm music`, one attribute per task.
# `defs` holds shared helpers; default.nix puts it in front of each program
# and the script runs the result with `jq -f`.
# All "is this the same song" rules live here, so every source matches alike.
{ ... }:

rec {

  # --- shared definitions ---------------------------------------------------
  defs = ''
    # Fold the Latin diacritics that actually appear in this library down to
    # ASCII. Not iconv //TRANSLIT: glibc renders several of these as "?" and a
    # question mark is a character that matches other question marks, which
    # turns unrelated titles into duplicates. An explicit table is longer and
    # cannot surprise us.
    #
    # Both cases are listed because ascii_downcase only touches ASCII, so
    # "İŞLEYİN" has to be folded before it can be lowercased.
    def deacc:
        gsub("[àáâãäåāăą]";"a") | gsub("[ÀÁÂÃÄÅĀĂĄ]";"a")
      | gsub("[çćĉċč]";"c")     | gsub("[ÇĆĈĊČ]";"c")
      | gsub("[èéêëēĕėęě]";"e") | gsub("[ÈÉÊËĒĔĖĘĚ]";"e")
      | gsub("[ğĝġģ]";"g")      | gsub("[ĞĜĠĢ]";"g")
      | gsub("[ıíìîïĩīĭįİ]";"i")
      | gsub("[ñńņň]";"n")      | gsub("[ÑŃŅŇ]";"n")
      | gsub("[òóôõöøōŏő]";"o") | gsub("[ÒÓÔÕÖØŌŎŐ]";"o")
      | gsub("[śŝşš]";"s")      | gsub("[ŚŜŞŠ]";"s")
      | gsub("[ùúûüũūŭůűų]";"u")| gsub("[ÙÚÛÜŨŪŬŮŰŲ]";"u")
      | gsub("[ýÿŷ]";"y")       | gsub("[ÝŸŶ]";"y")
      | gsub("[źżž]";"z")       | gsub("[ŹŻŽ]";"z")
      | gsub("[æÆ]";"ae") | gsub("ß";"ss") | gsub("[đĐ]";"d") | gsub("[þÞ]";"th");

    # A title or an artist reduced to the part that identifies it.
    #
    # The whole point of this tool's "is it already installed" answer is that
    # the same recording is filed under names that do not match literally:
    # "Don't Stop Me Now (Remastered 2011)" and "Dont Stop Me Now" are one
    # song. So: drop anything bracketed, drop a featured-artist tail, drop the
    # usual " - Remastered" style suffixes, then delete every character that is
    # not a letter or a digit — including spaces, which makes "Don't"/"Dont"
    # and "Hip Hop"/"Hip-Hop"/"HipHop" all land on the same key.
    #
    # This is also what makes a YouTube result comparable at all: "Ceza -
    # Suspus (Official Music Video)" and the library's "Suspus" reduce to the
    # same thing once the bracket is gone.
    def keyify:
      deacc | ascii_downcase
      | gsub("\\([^)]*\\)"; " ")
      | gsub("\\[[^\\]]*\\]"; " ")
      | gsub("\\b(feat|ft|featuring)\\b\\.?.*"; " ")
      | gsub("\\s-\\s(remaster|remastered|radio edit|single version|album version|mono version|stereo version|live|explicit|clean|bonus track|deluxe).*$"; " ")
      | gsub("[^a-z0-9]+"; "");

    # keyify, but it keeps what makes a version a version.
    #
    # keyify deliberately throws away "(Live)", "(Acoustic)", "(Karaoke)" and
    # "- Remastered" — right for "do I already own this song", where a remaster
    # is the same song. Badly wrong for deciding what to *delete*: under
    # keyify, "Insha Allah", "Insha Allah (Live & Acoustic)" and "Insha Allah
    # (Karaoke)" are one key, and a dedupe on that would remove two recordings
    # that are not copies of anything.
    #
    # So the destructive check gets its own, stricter key: the same folding,
    # minus the part that discards the version.
    def vkeyify:
      deacc | ascii_downcase
      | gsub("\\b(feat|ft|featuring)\\b\\.?.*"; " ")
      | gsub("[^a-z0-9]+"; "");

    def trim: gsub("^\\s+|\\s+$"; "");

    # "Bad Meets Evil;Bruno Mars" -> ["Bad Meets Evil", "Bruno Mars"].
    #
    # Only ";" and ", " are treated as separators. "&" is not: "Simon &
    # Garfunkel" is one artist, and there is no way to tell it apart from a
    # collaboration without a lookup we do not have.
    def artist_split: [ splits(";|,\\s") ] | map(trim) | map(select(length > 0));

    # The artist a track is filed under, per the rule this tool follows
    # everywhere: the first one named, never the joined string.
    def first_artist: (artist_split | first) // .;

    # "01 - Title" / "01. Title" / "01) Title" -> "Title".
    def strip_tracknum: sub("^[0-9]{1,3}\\s*[-._)]\\s*"; "") | trim;

    # Drop a leading "<artist> - " from a filename. $tokens arrives longest
    # first so that "Bad Meets Evil;Bruno Mars - x" loses the whole joined
    # name rather than just its first token.
    #
    # Each token is bound to $t before use: inside select(), a `$x | f(.)`
    # would evaluate the argument against $x rather than against the token,
    # which silently matches nothing.
    def strip_prefix($tokens):
      . as $b
      | ($b | ascii_downcase) as $lb
      | ([ $tokens[] | . as $t
           | select($lb | startswith(($t | ascii_downcase) + " - ")) ]
         | first) as $hit
      | if $hit then ($b[(($hit | length) + 3):] | trim) else $b end;

    def all_artists($adir):
      [ $adir ] + ($adir | artist_split) | unique_by(length) | sort_by(-length);

    def akeys_of($names):
      $names | map(keyify) | map(select(length > 0)) | unique;

    # One track record, from the path alone. Used by the filesystem scan and,
    # for its directory-derived fields, by the MPD reader too.
    #
    # Paths carry the same three fields the tags do because the tree was
    # written by deemix to known templates — Artist/Album/"NN - Title" or
    # "Artist - Title".
    def from_path($loc; $root; $rel):
      ($rel | split("/")) as $p
      | $p[0] as $adir
      | all_artists($adir) as $artists
      | ($p[-1] | sub("\\.[A-Za-z0-9]+$"; "")) as $base
      | (if ($p | length) > 2 then $p[1] else "" end) as $album
      | ($base | strip_tracknum | strip_prefix($artists) | strip_tracknum) as $title
      | { artist: $adir,
          first: ($adir | first_artist),
          album: ($album | strip_prefix($artists)),
          title: $title,
          artists: $artists,
          rel: $rel, root: $root, loc: $loc };

    # The index's two lookup maps plus its header. Shared by both readers so a
    # path-scanned index and an MPD-read one are the same object downstream.
    #
    # The maps hold positions into `tracks` rather than copies of it, so a
    # track filed under three artist spellings costs three integers instead of
    # three records.
    def index_of($tracks; $now; $source):
      { built: $now,
        source: $source,
        count: ($tracks | length),
        tracks: $tracks,
        by_key: (reduce range(0; $tracks | length) as $i ({};
                   reduce ($tracks[$i].akeys[]) as $ak (.;
                     .[$ak + ":" + $tracks[$i].tkey] += [$i]))),
        by_title: (reduce range(0; $tracks | length) as $i ({};
                     .[$tracks[$i].tkey] += [$i])),
        artist_dirs: ($tracks | map(.artist) | unique) };

    # A YouTube video title reduced to artist and track.
    #
    # YouTube has no metadata worth the name, so this is a parse of the one
    # string it does give: "Ceza - Suspus (Official Music Video)". The channel
    # is only a fallback, and a poor one — "Esen Müzik" is a label, not the
    # artist — so it is used only when there is no " - " to split on. A long
    # dash counts as one: "Queen – Bohemian Rhapsody" was filed under the
    # channel, "Queen Official".
    def yt_split($title; $channel):
      ($title
       | gsub("\\s+[–—]\\s+"; " - ")
       | gsub("\\([^)]*\\)"; " ")
       | gsub("\\[[^\\]]*\\]"; " ")
       | gsub("(?i)\\s*[-|]?\\s*(official\\s+)?(music\\s+)?(video|audio|visualizer|lyrics?|lyric video|full album|hd|hq|4k|remastered)\\s*$"; "")
       | gsub("\\s+"; " ") | trim) as $clean
      | ($clean | index(" - ")) as $i
      | if $i != null and $i > 0
        then { artist: ($clean[0:$i] | trim), title: ($clean[$i+3:] | trim) }
        else { artist: ($channel | gsub("(?i)\\s*-\\s*topic$"; "") | trim),
               title: $clean }
        end;
  '';

  # --- index, from a filesystem scan ----------------------------------------
  # stdin: every "<loc>\t<root>\t<rel>\t<size>\t<mtime>" scan line as a JSON
  # array of strings. Used when there is no MPD, or MPD does not answer.
  #
  # The size and time come from `find -printf`, at no extra cost: the time
  # lets `check-songs --deep` skip files it already decoded, and a music file
  # under a kilobyte holds no music, so it counts as unreadable — the scan's
  # stand-in for MPD finding nothing in a file.
  index = ''
    [ .[]
      | select(length > 0)
      | split("\t")
      | select(length >= 3)
      | . as $f
      | ($f[3] // "" | tonumber? // null) as $size
      | from_path($f[0]; $f[1]; $f[2])
      | . + { tkey: (.title | keyify),
              akeys: akeys_of(.artists),
              duration: 0,
              tagartist: "",
              size: $size,
              modified: ($f[4] // ""),
              readable: ($size == null or $size >= 1024) }
      | select(.tkey != "") ] as $tracks
    | index_of($tracks; $now; "scan")
  '';

  # --- index, from MPD ------------------------------------------------------
  # stdin: the awk-flattened listallinfo TSV as a JSON array of strings,
  # --arg strip: the leading path component to drop, --arg loc, --arg now.
  #
  # Keeps both the tags and the folder names: `health check-folders` works on
  # folder names, which do not always match the tags. A file with no duration
  # and no tags could not be decoded, so it is marked `readable: false`.
  mpdIndex = ''
    [ .[]
      | select(length > 0)
      | split("\t")
      | select(length >= 7)
      | { file: .[0], tagartist: .[1], albumartist: .[2], tagalbum: .[3],
          tagtitle: .[4],
          # Whole seconds. MPD reports "248.460", and every consumer of this
          # is either a shell doing integer arithmetic or an mm:ss display.
          duration: (.[5] | tonumber? // 0 | floor),
          format: .[6],
          modified: (.[7] // "") }
      | . as $m
      | (if ($strip != "") and ($m.file | startswith($strip + "/"))
         then $m.file[($strip | length) + 1:]
         else $m.file end) as $rel
      | select($rel | test("/"))
      | from_path($loc; ""; $rel) as $p
      | ($m.tagtitle | if . == "" then $p.title else . end) as $title
      | ($m.tagartist | if . == "" then $p.artist else . end) as $tagartist
      | $p + {
          title: $title,
          album: (if $m.tagalbum != "" then $m.tagalbum else $p.album end),
          tagartist: $tagartist,
          mpdfile: $m.file,
          duration: $m.duration,
          format: $m.format,
          modified: $m.modified,
          # No duration and no format is MPD saying "I opened this and got
          # nothing" — an empty or truncated file, not merely an untagged one.
          readable: (($m.duration > 0) and ($m.format != "")),
          tkey: ($title | keyify),
          akeys: akeys_of($p.artists + ($tagartist | all_artists($tagartist))
                          + ($m.albumartist | if . == "" then [] else [ . ] end))
        }
      | select(.tkey != "") ] as $tracks
    # The prefix is recorded, not just applied. It is worked out here, at read
    # time, from paths MPD actually returned — and the *update* that runs after
    # an install needs the same answer to name a directory MPD recognises.
    # Leaving it implicit meant updates were addressed to a path MPD had never
    # heard of, so it politely did nothing and the library went stale.
    | index_of($tracks; $now; "mpd") + { prefix: $strip }
  '';

  # --- normalize a Deezer search response ------------------------------------
  # stdin: a Deezer /search or /album/<id>/tracks response.
  deezerRows = ''
    [ .data[]?
      | select((.link // "") != "")
      | { src: "deezer", kind: "track",
          id: (.id // 0),
          link: .link,
          title: (.title_short // .title // ""),
          artist: (.artist.name // ""),
          album: (.album.title // $album // ""),
          duration: (.duration // 0) } ]
  '';

  # --- normalize the collection search types ---------------------------------
  # An artist, album or playlist is not a song: selecting it pulls in its
  # tracks. It uses the same row shape (with `kind`), so one list, preview and
  # install path serve all four.
  deezerArtistRows = ''
    [ .data[]?
      | select((.link // "") != "")
      | { src: "deezer", kind: "artist",
          id: (.id // 0), link: .link,
          title: "", artist: (.name // ""), album: "",
          duration: 0,
          detail: "\(.nb_album // 0) albums, \(.nb_fan // 0) fans" } ]
  '';

  deezerAlbumRows = ''
    [ .data[]?
      | select((.link // "") != "")
      | { src: "deezer", kind: "album",
          id: (.id // 0), link: .link,
          title: (.title // ""), artist: (.artist.name // ""),
          album: (.title // ""),
          duration: 0,
          detail: "\(.nb_tracks // 0) tracks" } ]
  '';

  deezerPlaylistRows = ''
    [ .data[]?
      | select((.link // "") != "")
      | { src: "deezer", kind: "playlist",
          id: (.id // 0), link: .link,
          title: (.title // ""), artist: (.user.name // "playlist"),
          album: "",
          duration: 0,
          detail: "\(.nb_tracks // 0) tracks" } ]
  '';

  # --- normalize a yt-dlp search result --------------------------------------
  # stdin: `yt-dlp --flat-playlist -J` output.
  # Drops entries with no duration (playlists, channels) and ones far longer
  # than a song (full albums, mixes).
  youtubeRows = ''
    [ .entries[]?
      | select((.id // "") != "")
      | select((.duration // 0) > 30 and (.duration // 0) < 1800)
      | yt_split((.title // ""); (.uploader // .channel // "")) as $s
      | { src: "youtube", kind: "track",
          id: (.id),
          link: ("https://www.youtube.com/watch?v=" + .id),
          title: $s.title,
          artist: $s.artist,
          album: "",
          duration: (.duration // 0) } ]
  '';

  # --- annotate --------------------------------------------------------------
  # stdin: normalized rows from any source. --slurpfile ix: the index.
  #
  #   installed  artist *and* title match something in the library
  #   maybe      the title matches under a different artist (a cover, a
  #              remix, or the song filed under a collaborator)
  #   new        nothing matches
  annotate = ''
    ($ix[0] // { tracks: [], by_key: {}, by_title: {} }) as $x
    | to_entries
    | map(
        .key as $i | .value as $t
        | if ($t.kind // "track") != "track" then
            # An artist, album or playlist cannot be "installed" — it is a
            # handle, and what it resolves to is checked track by track when it
            # is actually pulled in.
            $t + { i: $i, first: ($t.artist | first_artist),
                   state: "list", matches: [] }
          else
        ($t.title | keyify) as $tk
        | akeys_of(all_artists($t.artist)) as $aks
        | ([ $aks[] | $x.by_key[. + ":" + $tk] // empty ] | flatten | unique) as $hits
        | (($x.by_title[$tk] // []) | unique) as $thits
        | $t + {
            i: $i,
            first: ($t.artist | first_artist),
            state: (if ($hits | length) > 0 then "installed"
                    elif ($thits | length) > 0 then "maybe"
                    else "new" end),
            matches: ((if ($hits | length) > 0 then $hits else $thits end)
                      | map($x.tracks[.] | { artist, album, title, loc, rel })) }
          end)
  '';

  # --- preview ---------------------------------------------------------------
  # stdin: the annotated rows. --argjson i: which one fzf is sitting on.
  # Plain text, no color: fzf renders this in a pane, not a terminal we own.
  preview = ''
    (.[] | select(.i == $i)) as $r
    | [ "\($r.artist) — \($r.title)",
        "source   \($r.src)",
        "album    \(if $r.album == "" then "—" else $r.album end)",
        "length   \(($r.duration / 60 | floor)):\(if ($r.duration % 60) < 10 then "0" else "" end)\($r.duration % 60)",
        "goes to  \($r.first)/\(if $r.album == "" then $r.title else $r.album end)",
        "link     \($r.link)",
        "",
        (if $r.state == "installed" then "ALREADY IN YOUR LIBRARY"
         elif $r.state == "maybe" then "SAME TITLE, DIFFERENT ARTIST — check below"
         else "NOT IN YOUR LIBRARY" end) ]
      + (if ($r.matches | length) > 0
         then [ "" ] + ($r.matches | map("  \(.artist)/\(.album)/\(.title)"))
         else [] end)
    | .[]
  '';

  # --- the deep-check cache --------------------------------------------------
  # A full decode finds a track that breaks halfway, but is too slow to
  # repeat, so results are kept by modification time and a rerun only checks
  # new or changed files.

  # index + cache -> the paths that still need decoding, one per line.
  # Checked: files not in the cache, or whose modification time moved. Files
  # with no time (the filesystem reader gives none) are skipped; use --recheck.
  deepPending = ''
    ($cache[0] // {}) as $c
    | ($ix[0].tracks // [])
    | map(. as $t
          | select(
              $recheck
              or (($c | has($t.rel)) | not)
              or (($t.modified // "") != "" and ($c[$t.rel].mtime // "") != $t.modified)))
    | map(.rel)
    | (if $limit > 0 then .[0:$limit] else . end)
    | .[]
  '';

  # cache + this run's findings ({ rel: { error, duration } }) -> the new
  # cache. Clean results are kept too, so they are not checked again, and so
  # is each file's length, which a library read from the filesystem has no
  # other source for. Files that left the library are dropped.
  deepMerge = ''
    ($cache[0] // {}) as $c
    | ($ix[0].tracks // []) as $tracks
    | ($tracks | map({ key: .rel, value: (.modified // "") }) | from_entries) as $mtimes
    | ($results[0] // {}) as $r
    | ($checked | split("
") | map(select(length > 0))) as $rels
    | (reduce $rels[] as $rel ($c;
        .[$rel] = { mtime: ($mtimes[$rel] // ""),
                    error: ($r[$rel].error // ""),
                    duration: ($r[$rel].duration // 0) }))
    # The entry is bound before use. `$mtimes | has(.key)` reads .key from
    # $mtimes rather than from the entry — the same jq precedence trap as
    # strip_prefix, and it fails at runtime rather than quietly.
    | with_entries(. as $e | select($mtimes | has($e.key)))
  '';

  # The cache, reduced to just the files that are actually broken.
  deepErrors = ''
    . // {}
    | with_entries(select((.value.error // "") != ""))
    | map_values(.error)
  '';

  # --- health: songs ---------------------------------------------------------
  # --slurpfile ix: the index. --argjson deep: the ffprobe/decode findings,
  # as { "<rel>": "<error>" }, or {} when no deep pass ran.
  #
  #   unreadable  MPD found no duration and no format (empty or cut file)
  #   no-title /
  #   no-artist   tags a player needs are missing
  #   too-short   under `minDuration` seconds; usually a stopped download
  #   decode      ffmpeg complained reading the whole file (--deep only)
  #
  # Sorted worst first.
  healthSongs = ''
    ($deepfile[0] // {}) as $deep
    | ($ix[0] // { tracks: [] }) as $x
    | $x.tracks
    | map(
        . as $t
        # `.readable // true` would be wrong and was: jq's // treats *false* as
        # absent just like null, so it turns every unreadable file back into a
        # readable one and the check silently reports nothing. Compared against
        # false explicitly for that reason.
        | [ (if $t.readable == false then "unreadable" else empty end),
            (if ($t.tagartist // "") == "" and ($t.artist // "") == "" then "no-artist" else empty end),
            (if ($t.title // "") == "" then "no-title" else empty end),
            (if $t.readable != false and ($t.duration // 0) > 0
                and ($t.duration // 0) < $minDuration then "too-short" else empty end),
            (if ($deep[$t.rel] // "") | test("No such file|does not exist"; "i")
             then "missing" else empty end),
            (if (($deep[$t.rel] // "") != "")
                and (($deep[$t.rel]) | test("No such file|does not exist"; "i") | not)
             then "decode" else empty end) ] as $problems
        | select(($problems | length) > 0)
        | { rel: $t.rel,
            artist: (if ($t.tagartist // "") != "" then $t.tagartist else $t.artist end),
            title: $t.title,
            album: $t.album,
            duration: ($t.duration // 0),
            detail: ($deep[$t.rel] // ""),
            problems: $problems })
    | sort_by(
        (if (.problems | index("missing")) then 0
         elif (.problems | index("unreadable")) then 1
         elif (.problems | index("decode")) then 2
         elif (.problems | index("too-short")) then 3
         else 4 end))
  '';

  # --- health: duplicates ----------------------------------------------------
  # The same song more than once, whatever the file names. This check deletes,
  # so grouping is strict: same artist, same title *including* "(Live)" and
  # the like (vkeyify), same duration to the second, and same folder unless
  # --across-albums. A near-copy is kept, which is the safe way to be wrong.
  #
  # A song whose length is not known is never a duplicate: two "Interlude"s on
  # one album are two songs, and only their lengths say so. MPD knows every
  # length; a library read from the filesystem learns them from
  # `check-songs --deep` (--slurpfile deep: its cache).
  #
  # The copy that stays: 1. it decodes, 2. lossless over lossy, 3. longer,
  # 4. bigger (a cut-off copy is smaller, and the scan knows no lengths),
  # 5. shorter path (a stable tie-break, so a dry run and the fix agree).
  healthDuplicates = ''
    ($ix[0] // { tracks: [] }) as $x
    | ($broken[0] // {}) as $bad
    | ($deep[0] // {}) as $lengths
    | ($x.tracks // [])
    | map(select(.tkey != "")
          | . as $t
          | .duration = (if ($t.duration // 0) > 0 then $t.duration
                         else ($lengths[$t.rel].duration // 0) end)
          | select(.duration > 0))
    # The track is bound before any of these read it. `$bad | has(.rel)` looks
    # up .rel on $bad, not on the track — the same precedence trap as
    # strip_prefix and deepPending, and the third time it has been made here.
    # Inside a pipe, an argument is evaluated against whatever was piped in.
    | map(. as $t
          | $t + { gkey: (($t.akeys | sort | join("|")) + ":"
                          + ($t.title | vkeyify) + ":"
                          + (($t.duration // 0) | floor | tostring)
                          # The containing folder, unless asked to ignore it.
                          #
                          # Four copies of one track in one album folder are
                          # unambiguously junk. The same track on "One", "One
                          # (Arabic Version)" and "One (Turkish Version)" is
                          # not: those are editions someone assembled, and
                          # deleting from two of them to satisfy a dedupe
                          # leaves three incomplete albums. Same folder is the
                          # default for that reason; --across-albums opts into
                          # the broader, riskier reading.
                          + (if $acrossAlbums then ""
                             else ":" + ($t.rel | split("/")[0:-1] | join("/"))
                             end)),
                   lossless: (if ($t.rel | ascii_downcase | test("\\.(flac|wav)$"))
                              then 1 else 0 end),
                   broken: (if ($bad | has($t.rel)) or $t.readable == false
                            then 1 else 0 end) })
    | group_by(.gkey)
    | map(select(length > 1))
    | map(sort_by([.broken, -.lossless, -(.duration // 0), -(.size // 0),
                   (.rel | length), .rel])
          | { artist: (if (.[0].tagartist // "") != "" then .[0].tagartist else .[0].artist end),
              title: .[0].title,
              loc: .[0].loc,
              keep: .[0].rel,
              copies: length,
              drop: (.[1:] | map({ rel: .rel,
                                   duration: (.duration // 0),
                                   lossless: .lossless,
                                   broken: .broken })) })
    | sort_by(-.copies)
  '';

  # --- health: folders -------------------------------------------------------
  # --slurpfile ix: the index. One plan row per artist folder whose name holds
  # more than one artist, with the folder it belongs in. `to` reuses an
  # existing folder, so "Ceza;Killa Hakan" folds into "Ceza", not a new one.
  healthFolders = ''
    ($ix[0] // { tracks: [], artist_dirs: [] }) as $x
    | ($x.artist_dirs | map({ key: keyify, value: . }) | from_entries) as $existing
    | $x.tracks
    | map(select(.artist != .first))
    | group_by(.artist)
    | map({ from: .[0].artist,
            to: ($existing[.[0].first | keyify] // .[0].first),
            loc: .[0].loc,
            files: length,
            albums: (map(.rel | split("/") | if length > 2 then .[1] else "" end)
                     | map(select(length > 0)) | unique) })
    | sort_by(-.files)
  '';

  # --- small programs -------------------------------------------------------

  # --arg want, candidate names on stdin as raw text. Emits the candidate that
  # means the same thing as $want, or "" when none does. Behind sm_pick_dir.
  pick = ''
    ($want | keyify) as $w
    | split("\n")
    | map(select(length > 0))
    | ([ .[] | select(keyify == $w) ] | first) // ""
  '';

  # One artist credit on stdin as raw text, the first artist named on stdout.
  first = ''
    first_artist
  '';

  # ffprobe -show_format -show_streams JSON on stdin.
  # Both tag blocks are merged: MP3 and FLAC keep tags on the format, Ogg and
  # Opus (YouTube downloads) on the stream. Keys are lowercased to match.
  tags = ''
    (((.format.tags // {}) + ([ .streams[]?.tags // {} ] | add // {}))
     | with_entries(.key |= ascii_downcase)) as $t
    | { artist: ($t.artist // $t.album_artist // $t.albumartist // ""),
        albumartist: ($t.album_artist // $t.albumartist // ""),
        album: ($t.album // ""),
        title: ($t.title // "") }
  '';

  # A Deezer track object on stdin, the best match for a broken song out.
  # --arg artist, --arg title: what the broken song claims to be.
  # Only an artist *and* title match counts; otherwise the caller tries
  # YouTube instead of installing a wrong song.
  bestMatch = ''
    ($title | keyify) as $tk
    | akeys_of(all_artists($artist)) as $aks
    | [ .[]
        | select((.title | keyify) == $tk)
        | select((akeys_of(all_artists(.artist)) | any(. as $a | $aks | index($a))) // false) ]
    | (first // null)
    | if . == null then "" else .link end
  '';

  # One normalized row on stdin; its "<artist key>:<title key>" keys out, one a
  # line. The same keys the index files a song under (by_key), so two rows
  # share a key exactly when annotate would call them the same song.
  rowKeys = ''
    (.title | keyify) as $tk
    | akeys_of(all_artists(.artist))[]
    | . + ":" + $tk
  '';

  # --- playlists: entries whose song has moved -------------------------------
  # stdin: one playlist file as raw text. --slurpfile ix: the library index.
  # --arg prefix: the folder entries start with ("Artists"), since a playlist
  # names songs from MPD's music folder, one level above the artist tree.
  #
  # A playlist names songs by path, and a path goes stale whenever a song
  # moves: a multi-artist folder folded into the first artist, a duplicate
  # removed, a broken copy reinstalled under another name. An entry whose file
  # is gone is pointed at the same song where it is now — the same file name
  # elsewhere (a folder fold keeps names), else the same artist and title (a
  # reinstall renames). Only a candidate on the same album or under the same
  # first artist is taken: a wrong song is worse than a dead line, which is
  # left as it was.
  #
  # Out: { text, fixed, dead, total }. Comments, blank lines and entries
  # outside the prefix (a stream, a path elsewhere) are kept untouched.
  playlistFix = ''
    ($ix[0] // { tracks: [], by_key: {} }) as $x
    | ($x.tracks | map({ key: .rel, value: true }) | from_entries) as $have
    | (reduce range(0; $x.tracks | length) as $i ({};
         .[$x.tracks[$i].rel | split("/") | last] += [$i])) as $by_name
    | split("\n") as $raw
    | (($raw | length) > 0 and $raw[-1] == "") as $trailing
    | (if $trailing then $raw[0:-1] else $raw end)
    | map(sub("\r$"; "") as $l
          | if $l == "" or ($l | startswith("#"))
               or (($l | startswith($prefix + "/")) | not)
            then { line: $l, state: "other" }
            else
              $l[($prefix | length) + 1:] as $rel
              | if $have[$rel] then { line: $l, state: "ok" }
                else
                  from_path(""; ""; $rel) as $e
                  | ($e.album | keyify) as $ak
                  | ($e.first | keyify) as $fk
                  | ($by_name[$rel | split("/") | last] // []) as $same
                  | (if ($same | length) > 0 then $same
                     else [ akeys_of($e.artists)[] as $a
                            | ($x.by_key[$a + ":" + ($e.title | keyify)] // [])[] ]
                          | unique
                     end) as $cand
                  | [ $cand[] | $x.tracks[.] as $t
                      | { rel: $t.rel,
                          score: ((if ($t.album | keyify) == $ak then 2 else 0 end)
                                  + (if ($t.first | keyify) == $fk then 1 else 0 end)) } ]
                  | sort_by([-.score, (.rel | length), .rel])
                  | (if length > 0 and .[0].score > 0 then .[0].rel else null end) as $new
                  | if $new == null then { line: $l, state: "dead" }
                    else { line: ($prefix + "/" + $new), state: "fixed" } end
                end
            end)
    | { text: ((map(.line) | join("\n")) + (if $trailing then "\n" else "" end)),
        fixed: (map(select(.state == "fixed")) | length),
        dead: (map(select(.state == "dead")) | length),
        total: (map(select(.state != "other")) | length) }
  '';
}
