# storage-manager — `sm`, a command that manages the music library.
#
# How it works:
#   1. `sm music search` finds songs on Deezer and YouTube and marks the
#      ones you already own (from a cached index of the library, or MPD).
#   2. Picked songs are downloaded and filed as Artist/Album/Track, under
#      the first artist named. The library can be on another machine (SSH).
#   3. `sm music health` finds broken, misfiled and duplicate songs, and
#      `sm music repair` runs those checks in order and fixes them.
#   4. Optional (music.lists): the Deezer account's loved tracks, playlists
#      and favourite albums are installed and kept installed, every half hour.
#   5. Optional (music.mirror): a phone keeps a copy of the library. New and
#      changed songs go over when it is on Wi-Fi, a copy damaged on the phone
#      is sent again, and the phone's playlists are kept pointing at songs.
#   6. Optional: a bot installs music links posted to a Matrix room, and
#      finds the closest match for a song's name (Deezer, else YouTube).
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/storage-manager ];
#              with the Deezer login cookie: services.storage-manager.music.arl = vault."<item>".key;
# Settings:    music.arl and music.room.password, in the host file from the vault
{ config, pkgs, lib, hostName, ... }:

let
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
  cfg = config.services.storage-manager;
  music = cfg.music;
  mirror = music.mirror;
  lists = music.lists;
  voice = import ../../helpers/voice-helper.nix { };
  useMpd = music.mpd.enable && voice.allowsMpd music.mpd.host;
  mirrorMpd = mirror.mpd.host != "" && voice.allowsMpd mirror.mpd.host;

  bit = b: if b then "1" else "0";

  mirrorUnit = "matrix-storage-manager-music-mirror";

  # `sm music lists` reads the Deezer account with deezer-py, the library
  # deemix itself logs in with, so it sees what deemix sees.
  listsPython = pkgs.python3.withPackages (ps: [ ps.deezer-py ]);
  listsScript = import ./music-lists-script.nix { inherit pkgs; };

  # deemix, patched to download again (the deemix module, imported below).
  deemix = config.programs.deemix.package;
  listsConfig = pkgs.writeText "sm-music-lists.json" (builtins.toJSON {
    inherit (lists) playlists lovedTracks albums exclude batch playlistFiles;
  });

  jq = import ./music-jq.nix { };

  # Each program is its own store file, carrying the shared definitions with
  # it, so the script runs `jq -f <path>` and never holds jq source inside a
  # bash string — where it would need a second layer of quoting to survive.
  mkJq = name: program: pkgs.writeText "sm-${name}.jq" (jq.defs + "\n" + program);

  jqPrograms = {
    index = jq.index;
    mpd-index = jq.mpdIndex;
    deezer-rows = jq.deezerRows;
    deezer-artist-rows = jq.deezerArtistRows;
    deezer-album-rows = jq.deezerAlbumRows;
    deezer-playlist-rows = jq.deezerPlaylistRows;
    youtube-rows = jq.youtubeRows;
    annotate = jq.annotate;
    preview = jq.preview;
    health-songs = jq.healthSongs;
    deep-pending = jq.deepPending;
    deep-merge = jq.deepMerge;
    deep-errors = jq.deepErrors;
    health-folders = jq.healthFolders;
    health-duplicates = jq.healthDuplicates;
    pick = jq.pick;
    first = jq.first;
    tags = jq.tags;
    best-match = jq.bestMatch;
    row-keys = jq.rowKeys;
    playlist-fix = jq.playlistFix;
  };

  # SM_JQ_INDEX, SM_JQ_MPD_INDEX, … — one preamble line per program, derived
  # from the set above so adding a program is one line in one place.
  jqPreamble = lib.concatStrings (lib.mapAttrsToList
    (name: program:
      let var = lib.toUpper (builtins.replaceStrings [ "-" ] [ "_" ] name);
      in "      SM_JQ_${var}=\"${mkJq name program}\"\n")
    jqPrograms);

  # `find` predicates for the configured formats, in the two shapes the script
  # needs them: one string to interpolate into a command sent to another host,
  # one array for the local find that never goes near a second shell.
  findExpr = lib.concatStringsSep " -o "
    (map (ext: "-iname '*.${ext}'") music.formats);

  findArgs = lib.concatStringsSep " -o "
    (map (ext: "-iname \"*.${ext}\"") music.formats);

  sshArgs = lib.concatStringsSep " " ([ "ssh" ] ++ music.sshOptions);

  # deemix settings, for the config folder this module owns (not ~/.config).
  # All folder options are off: deemix drops files flat into staging and `sm`
  # picks the folder, so an "A;B" artist folder is never created.
  # Every tag is on: a missing tag can only be fixed by downloading again.
  deemixSettings = {
    downloadLocation = music.stagingPath;
    tracknameTemplate = "%artist% - %title%";
    albumTracknameTemplate = "%tracknumber% - %title%";
    playlistTracknameTemplate = "%position% - %artist% - %title%";
    createPlaylistFolder = false;
    createArtistFolder = false;
    createAlbumFolder = false;
    createCDFolder = false;
    createSingleFolder = false;
    createStructurePlaylist = false;
    padTracks = true;
    paddingSize = "0";
    illegalCharacterReplacer = "_";
    queueConcurrency = 3;
    maxBitrate = "9"; # FLAC; the CLI's -b overrides it per run anyway
    fallbackBitrate = true;
    fallbackSearch = false;
    fallbackISRC = true;
    logErrors = true;
    logSearched = false;
    overwriteFile = "n";
    createM3U8File = false;
    syncedLyrics = false;
    embeddedArtworkSize = 1000;
    embeddedArtworkPNG = false;
    # No cover.jpg files: the library has none, and the installer would have
    # to skip them in staging.
    saveArtwork = false;
    saveArtworkArtist = false;
    jpegImageQuality = 90;
    dateFormat = "Y-M-D";
    albumVariousArtists = true;
    removeAlbumVersion = false;
    removeDuplicateArtists = true;
    featuredToTitle = "0";
    titleCasing = "nothing";
    artistCasing = "nothing";
    executeCommand = "";
    tags = {
      title = true;
      artist = true;
      artists = true;
      album = true;
      cover = true;
      trackNumber = true;
      trackTotal = true;
      discNumber = true;
      discTotal = true;
      albumArtist = true;
      genre = true;
      year = true;
      date = true;
      explicit = true;
      isrc = true;
      length = true;
      barcode = true;
      bpm = true;
      replayGain = true;
      label = true;
      lyrics = true;
      syncedLyrics = false;
      copyright = true;
      composer = true;
      involvedPeople = true;
      source = false;
      rating = false;
      savePlaylistAsCompilation = false;
      useNullSeparator = false;
      saveID3v1 = true;
      multiArtistSeparator = "default";
      singleAlbumArtist = false;
      coverDescriptionUTF8 = false;
    };
  };

  deemixConfig = pkgs.writeText "sm-deemix-config.json"
    (builtins.toJSON deemixSettings);

  # The Matrix room bot. (`let` is recursive, so roomConfig below can use
  # `sm`, which is defined after it.)
  roomPython = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  # bot.py imports matrix_client.py, so both are copied into one store folder.
  roomSrc = pkgs.runCommand "music-room-src" { } ''
    mkdir -p $out
    cp ${import ./music-room-script.nix { inherit pkgs; }} $out/bot.py
    cp ${import ../../../modules/server/synapse/matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
  '';

  roomConfig = pkgs.writeText "music-room.json" (builtins.toJSON {
    homeserver = music.room.homeserver;
    login = music.room.login;
    password = music.room.password;
    roomName = music.room.name;
    owners = music.room.owners;
    statePath = music.room.statePath;
    installTimeout = music.room.installTimeout;
    replyLines = music.room.replyLines;
    maxLinks = music.room.maxLinks;
    # The very same `sm` this module installs, by store path: the bot runs
    # under systemd with no login shell, where $PATH is not the user's.
    smCommand = [ "${sm}/bin/sm" ];
  });

  # `sm music health -h` is a screen of its own like `sm -h`: music is a
  # topic, health a topic inside it, and a command with no topic of its own
  # gets a screen made from its line (printer-helper).
  smHealth = {
    name = "health";
    description = "Find unreadable, misfiled and duplicated songs, and fix them when asked.";
    usage = "sm music health <check> [fix] [options]";
    help = [
      {
        section = "Checks";
        items = [
          { action = "check-all"; desc = "All three checks below, reporting only"; }
          { action = "check-songs"; desc = "Unreadable, untagged, too-short and corrupt files"; }
          { action = "check-songs fix"; desc = "Reinstall them — Deezer first, YouTube when Deezer has nothing"; }
          { action = "check-folders"; desc = "Artist folders naming more than one artist"; }
          { action = "check-folders fix"; desc = "Fold them into the first artist named"; }
          { action = "check-duplicated"; desc = "The same song in the library more than once"; }
          { action = "check-duplicated fix"; desc = "Delete the extra copies, keeping the best of each"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--deep"; desc = "Decode every file, not just check its tags (check-songs)"; }
          { action = "--recheck"; desc = "Decode again, ignoring what was already checked (check-songs)"; }
          { action = "--limit <n>"; desc = "Decode at most this many files this run (check-songs --deep)"; }
          { action = "--force"; desc = "Delete a duplicate rather than leave it (check-folders fix)"; }
          { action = "--across-albums"; desc = "Also treat one song on two albums as duplicated (check-duplicated)"; }
          { action = "--json"; desc = "Machine-readable output, for a runner (one check at a time)"; }
          { action = "-y, --yes"; desc = "Do not ask before changing the library (fix)"; }
        ];
      }
    ];
  };

  smMusic = {
    name = "music";
    description = "Find music, know what you already own, and file it as Artist/Album/Track.";
    usage = "sm music <command> [args] [options]";
    help = [
      {
        section = "Commands";
        items = [
          { action = "search \"<name>\""; desc = "Search Deezer then YouTube, pick from the list, download and file it"; }
          { action = "install <link>..."; desc = "Install Deezer tracks, albums, playlists or artists, or YouTube videos; a playlist is also written to the playlists folder"; }
          { action = "fetch <deezer|youtube> <id> <dir>"; desc = "Fetch one track to an empty staging folder without changing the library"; }
          { action = "index"; desc = "Re-read the library so the installed marks are current"; }
          { action = "pull"; desc = "Pick music on the machine that holds it and copy it here, same path"; }
          { action = "status"; desc = "Every path this tool uses, and whether it answers"; }
          { action = "health <check>"; desc = "Broken, misfiled and duplicated songs — sm music health -h"; }
          { action = "repair"; desc = "Decode every song, tidy folders and copies, reinstall what is broken"; }
          { action = "lists"; desc = "The Deezer account's own lists, installed and kept so — sm music lists -h"; }
          { action = "mirror"; desc = "The phone's copy of the library — sm music mirror -h"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--limit <n>"; desc = "How many results to ask for (search); most songs to download (install)"; }
          { action = "--source <s>"; desc = "deezer, youtube or both (search)"; }
          { action = "--type <t>"; desc = "track, artist, album or playlist (search)"; }
          { action = "--whole"; desc = "Let deemix fetch a link the API will not list (install)"; }
          { action = "--json"; desc = "Machine-readable output, for a runner"; }
          { action = "--albums"; desc = "Pick whole albums rather than single tracks (pull)"; }
          { action = "--dry-run"; desc = "List what would be copied and stop (pull)"; }
          { action = "--refresh"; desc = "Re-read the library first (search)"; }
          { action = "--no-skip"; desc = "Install what you already own, replacing it (install)"; }
          { action = "--tidy"; desc = "Also fold multi-artist folders and drop duplicate copies (repair)"; }
          { action = "--reinstall"; desc = "Reinstall the broken songs it finds, not just list them (repair)"; }
          { action = "-y, --yes"; desc = "Do not ask before changing the library (repair)"; }
          { action = "-h, --help"; desc = "Show this help; works after any command"; }
        ];
      }
      {
        section = "In the list";
        items = [
          { action = "dz / yt"; desc = "Which source the result came from"; }
          { action = "●"; desc = "Already in your library — same artist, same song"; }
          { action = "◐"; desc = "Same title under a different artist — a cover, or a collaboration filed elsewhere"; }
          { action = "○"; desc = "Not in your library"; }
          { action = "▸"; desc = "An artist, album or playlist — selecting it pulls in its tracks"; }
          { action = "tab"; desc = "Pick several; enter installs all of them"; }
        ];
      }
      {
        section = "Logs";
        items = [
          { action = "matrix log music"; desc = "Every install, replace, repair and tidy"; }
        ];
      }
    ];

    paths = [
      { name = "install to"; path = music.artistsPath; desc = "Artist/Album/Track — a track goes under the first artist named"; }
      { name = "library"; path = if useMpd then "mpd://${music.mpd.host}:${toString music.mpd.port}" else lib.concatStringsSep ", " music.libraryPaths; desc = "Read to decide what you already own"; }
      { name = "index"; path = music.indexPath; desc = "That read, cached — rebuilt by `sm music index`"; }
      { name = "health"; path = music.healthPath; desc = "The last `check-songs` report"; }
      { name = "decoded"; path = music.deepCachePath; desc = "What --deep has already checked, so it need not check it twice"; }
      { name = "pull from"; path = music.pull.source; desc = "`sm music pull` browses ${music.pull.subdir}/ under here"; }
      { name = "pull to"; path = music.pull.target; desc = "…and copies what you pick to the same path below here"; }
      { name = "staging"; path = music.stagingPath; desc = "Where deemix writes before a file is filed"; }
      { name = "deemix config"; path = "${cfg.statePath}/deemix"; desc = "This module's own, not ~/.config/deemix"; }
      { name = "playlists"; path = music.playlistsPath; desc = "MPD playlists beside the library: the phone's, the Deezer lists', and Deezer playlists installed from a link"; }
      { name = "lists state"; path = "${cfg.statePath}/music-lists.json"; desc = "What the last Deezer lists check saw, song by song"; }
      { name = "mirror state"; path = "${cfg.statePath}/music-mirror.json"; desc = "The phone copy's last run, and what it compared"; }
      { name = "log"; path = cfg.logPath; desc = "One JSON record per install"; }
    ];

    topics = [ smHealth smLists smMirror ];
  };

  smLists = {
    name = "lists";
    description = "Install the Deezer account's own lists and keep them installed.";
    usage = "sm music lists [status|sync|login]";
    help = [
      {
        section = "Commands";
        items = [
          { action = "status"; desc = "Each list the last check saw: its songs, how many are here, how many failed"; }
          { action = "sync"; desc = "Read the lists now, install up to ${toString lists.batch} missing songs, write the playlists"; }
          { action = "login"; desc = "Whether Deezer still takes the login (the ARL in the vault)"; }
        ];
      }
      {
        section = "What it follows";
        items = [
          { action = "loved tracks"; desc = if lists.lovedTracks then "yes" else "no (music.lists.lovedTracks)"; }
          { action = "playlists"; desc = "${lists.playlists} (music.lists.playlists: all, own or none)"; }
          { action = "favourite albums"; desc = if lists.albums then "yes" else "no (music.lists.albums)"; }
          { action = "how often"; desc = "every ${lists.interval}, on the machine that holds the library"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--json"; desc = "The run's summary as JSON, for a runner (sync)"; }
          { action = "-h, --help"; desc = "Show this help"; }
        ];
      }
    ];
  };

  smMirror = {
    name = "mirror";
    description = "Keep the phone's copy of the library the same as the library.";
    usage = "sm music mirror [status|run|check] [options]";
    help = [
      {
        section = "Commands";
        items = [
          { action = "status"; desc = "The phone, what is waiting for it, and the last run"; }
          { action = "run"; desc = "Copy what differs now (the timer does this every ${mirror.interval})"; }
          { action = "check"; desc = "A run that also compares every song byte by byte (slow)"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--first"; desc = "The first run, after `sm music repair` (run)"; }
          { action = "--delete-extra"; desc = "On the first run, delete songs only the phone has (run)"; }
          { action = "--dry-run"; desc = "Say what a run would do, and do nothing (run)"; }
          { action = "--max-delete <n>"; desc = "Let this run delete up to n songs from the phone (run)"; }
          { action = "--json"; desc = "With --dry-run: the plan as JSON"; }
        ];
      }
    ];
  };

  sm = printer.mkApp {
    name = "sm";
    description = "Storage manager: find music, know what you already own, file it correctly.";
    usage = "sm <domain> <command> [args]";

    help = [
      {
        section = "Domains";
        items = [
          { action = "music <command>"; desc = "Search, install, index, pull and check the music library — sm music -h"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--json"; desc = "Machine-readable help"; }
          { action = "-h, --help"; desc = "Show this help; works at any depth (sm music health -h)"; }
        ];
      }
    ];

    topics = [ smMusic ];

    runtimeInputs = with pkgs; [
      openssh
      rsync
      fzf
      curl
      ffmpeg
      findutils
      gawk
      gnused
      gnugrep
      coreutils
      bash
      yt-dlp
      deemix
    ];

    # The _OVERRIDE forms let a test point at a scratch library without a
    # rebuild — the same convention security-manager and fct use.
    preamble = ''
      # Every tool sm runs comes from Nix and finds its own libraries. An
      # LD_LIBRARY_PATH inherited from the session can name a library built
      # for a newer glibc than sm's, and ffmpeg then does not start at all:
      # yt-dlp says "ffprobe and ffmpeg not found" and every YouTube install
      # fails, while a tag read (ffprobe) silently comes back empty.
      unset LD_LIBRARY_PATH

      MATRIX_LOG_HOST="${hostName}"
      MATRIX_LOG_FILE="${cfg.logPath}"

      SM_ARTISTS="''${SM_ARTISTS_OVERRIDE:-${music.artistsPath}}"
      SM_INDEX="''${SM_INDEX_OVERRIDE:-${music.indexPath}}"
      SM_STAGING="''${SM_STAGING_OVERRIDE:-${music.stagingPath}}"
      SM_STATE_DIR="''${SM_STATE_DIR_OVERRIDE:-${cfg.statePath}}"
      SM_DEEMIX_DIR="$SM_STATE_DIR/deemix"
      SM_BITRATE="${music.bitrate}"
      SM_SEARCH_LIMIT="${toString music.searchLimit}"
      SM_INDEX_MAX_AGE="${toString music.indexMaxAge}"

      # One location per line rather than a delimiter, because a location
      # contains a colon and may contain almost anything else.
      if [ -n "''${SM_LIBRARIES_OVERRIDE:-}" ]; then
        mapfile -t SM_LIBRARIES <<< "$SM_LIBRARIES_OVERRIDE"
      else
        SM_LIBRARIES=( ${lib.concatMapStringsSep " " lib.escapeShellArg music.libraryPaths} )
      fi
      SM_SSH=( ${sshArgs} )
      SM_FIND_EXPR="${findExpr}"
      SM_FIND_ARGS=( ${findArgs} )

      SM_MPD_ENABLE="${bit useMpd}"
      SM_MPD_HOST="${music.mpd.host}"
      SM_MPD_PORT="${toString music.mpd.port}"
      SM_MPD_PASSWORD="${music.mpd.password}"
      SM_MPD_TIMEOUT="${toString music.mpd.timeout}"
      SM_MPD_STRIP="${music.mpd.stripPrefix}"
      SM_MPD_PREFIX="${music.mpd.stripPrefix}"

      SM_YT_CLIENTS="${lib.concatStringsSep "," music.youtube.playerClients}"
      SM_YT_FORMAT="${music.youtube.format}"
      SM_YT_LIMIT="${toString music.youtube.searchLimit}"

      SM_PULL_SOURCE="''${SM_PULL_SOURCE_OVERRIDE:-${music.pull.source}}"
      SM_PULL_TARGET="''${SM_PULL_TARGET_OVERRIDE:-${music.pull.target}}"
      SM_PULL_SUBDIR="${music.pull.subdir}"

      SM_HEALTH="''${SM_HEALTH_OVERRIDE:-${music.healthPath}}"
      SM_DEEP_CACHE="''${SM_DEEP_CACHE_OVERRIDE:-${music.deepCachePath}}"
      SM_DEEP_JOBS="${toString music.deepJobs}"
      SM_MIN_DURATION="${toString music.minDuration}"

      SM_PLAYLISTS="''${SM_PLAYLISTS_OVERRIDE:-${music.playlistsPath}}"

      SM_LISTS_ENABLE="${bit lists.enable}"
      SM_LISTS_PY="${listsPython}/bin/python3"
      SM_LISTS_SCRIPT="${listsScript}"
      SM_LISTS_CONFIG="${listsConfig}"

      SM_MIRROR_TARGET="''${SM_MIRROR_TARGET_OVERRIDE:-${lib.optionalString mirror.enable mirror.target}}"
      SM_MIRROR_PLAYLISTS="''${SM_MIRROR_PLAYLISTS_OVERRIDE:-${lib.optionalString mirror.enable mirror.playlistsPath}}"
      SM_MIRROR_TERMUX="''${SM_MIRROR_TERMUX_OVERRIDE:-${bit mirror.termux}}"
      SM_MIRROR_WIFI_ONLY="''${SM_MIRROR_WIFI_ONLY_OVERRIDE:-${bit mirror.wifiOnly}}"
      SM_MIRROR_MIN_BATTERY="${toString mirror.minBattery}"
      SM_MIRROR_MAX_DELETE="${toString mirror.maxDelete}"
      SM_MIRROR_VERIFY_EVERY="${toString mirror.compareEvery}"
      SM_MIRROR_VERIFY_MB="${toString mirror.compareMegabytes}"
      SM_MIRROR_MPD_HOST="${lib.optionalString mirrorMpd mirror.mpd.host}"
      SM_MIRROR_MPD_PORT="${toString mirror.mpd.port}"
      SM_MIRROR_MPD_PASSWORD="${mirror.mpd.password}"
      # "-", not ":-": a test sets it to nothing to keep installs from
      # starting the real unit.
      SM_MIRROR_UNIT="''${SM_MIRROR_UNIT_OVERRIDE-${lib.optionalString mirror.enable "${mirrorUnit}.service"}}"

${jqPreamble}    '';

    extraLibs = [
      (import ./storage-manager-lib.nix { })
      (import ./mpd-script.nix { })
      (import ./youtube-script.nix { })
      (import ./music-script.nix { })
      (import ./mirror-script.nix { })
    ];

    text = import ./storage-manager-script.nix { };
  };

in
{
  imports = [ ../../../modules/home-manager/apps/deemix ];   # programs.deemix.package: deemix, patched to download again

  options.services.storage-manager = {
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = sm;
      description = "Storage Manager command for local services.";
    };
    statePath = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/.local/state/matrix/storage-manager";
      description = ''
        Folder for files `sm` can rebuild: the index and deemix config.

        Under `.local/state` because none of it needs syncing or backup; a
        lost index costs one `sm music index`.
      '';
    };

    logPath = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/.local/share/matrix/${hostName}-storage_logs.json";
      defaultText = lib.literalExpression ''"~/.local/share/matrix/''${hostName}-storage_logs.json"'';
      description = ''
        JSON log, one line per install, replace, repair or tidy.

        The `matrix log` command reads it once the path is listed in
        `services.matrix.logPaths`. The journal gets the same
        events under `-t matrix-storage-manager`.
      '';
    };

    music = {
      artistsPath = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "riley@100.64.0.12:/home/riley/Storage/Voice/Music/Artists";
        description = ''
          Where downloads are filed, as Artist/Album/Track folders.

          One of three forms (every path option here takes all three):

          ```
          /home/sam/Music                             a local path
          user@host:/path                             scp form, port 22
          ssh://user@host:8022/path                   URI form, any port
          ```

          Use the URI form for a host whose SSH port is not 22 (logos uses
          8022).

          A track with several artists goes under the *first* one named. An
          existing folder whose name matches (ignoring case, accents and
          punctuation) is reused, so "Adrián Berenguer" does not get a second
          folder next to "Adrian Berenguer".
        '';
      };

      libraryPaths = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ music.artistsPath ];
        defaultText = lib.literalExpression "[ config.services.storage-manager.music.artistsPath ]";
        description = ''
          Folders of music you already own, so search can mark it.

          Same forms as `artistsPath`. Anything listed here counts as owned,
          but only `artistsPath` is written to. Each entry has its own host and
          port, so a library on mjolnir and one on the phone can sit side by
          side.

          Read from file *paths*, not tags: the library host has no ffprobe,
          and the tree follows known deemix templates, so the paths hold the
          same fields the tags would.
        '';
      };

      indexPath = lib.mkOption {
        type = lib.types.str;
        default = "${cfg.statePath}/music-index.json";
        description = "The cached library scan. Always local: it is rebuilt, never moved.";
      };

      stagingPath = lib.mkOption {
        type = lib.types.str;
        default = "${cfg.statePath}/staging";
        description = ''
          Local folder downloads land in before they are filed.

          Local even when the library is remote: the tags must be read before
          filing, and reading them over SSH would cost a round trip per track.
        '';
      };

      bitrate = lib.mkOption {
        type = lib.types.str;
        default = "flac";
        example = "320";
        description = ''
          Audio quality to download from Deezer.

          Passed to `deemix -b`; "flac", "320" and "128" are the useful values.
          Falls back to the next one down when the account or the track cannot
          supply it.
        '';
      };

      searchLimit = lib.mkOption {
        type = lib.types.int;
        default = 40;
        description = ''
          How many results a search asks Deezer for.

          Be generous: you pick from the list by eye in fzf.
        '';
      };

      indexMaxAge = lib.mkOption {
        type = lib.types.int;
        default = 86400;
        description = ''
          Seconds before a search rebuilds the index instead of reading it.

          The index only goes stale when something other than `sm` changes the
          library (`sm` rebuilds it after every install), so a day is plenty.
        '';
      };

      formats = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "flac" "mp3" "m4a" "opus" "ogg" "wav" ];
        description = "File extensions that count as music. Used when scanning the library and when collecting a download.";
      };

      sshOptions = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [
          "-o"
          "BatchMode=yes"
          "-o"
          "ConnectTimeout=10"
          "-o"
          "StrictHostKeyChecking=accept-new"
          "-o"
          "ServerAliveInterval=15"
          "-o"
          "ServerAliveCountMax=4"
        ];
        description = ''
          Extra options for every SSH connection `sm` makes.

          Not the place for `-p`: a port belongs to one location, so write it
          into that location with the `ssh://` form.

          BatchMode makes a dead library host fail at once (and show in
          `sm music status`) instead of waiting at a password prompt. With
          BatchMode on, an unknown host key is a hard failure, hence
          `accept-new`: a new host is trusted on first use, and a changed key
          is still refused. The fleet's own keys are pinned by the ssh app
          (`programs.ssh.knownHosts`, from the vault).

          ServerAlive* end a connection whose other side went away (a phone
          that left the Wi-Fi mid-copy) in about a minute, instead of leaving
          the copy hanging until something kills it.
        '';
      };

      pull = {
        source = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "riley@100.64.0.12:/home/riley/Storage/Voice";
          description = ''
            The machine and folder that hold the full music collection.

            The `sm music pull` command lists what is there and copies what you
            pick to `target`, at the same relative path. Same forms as
            `artistsPath`.

            It is the far end of the sync pair that pushes music up from here.
            The local copy is kept empty on purpose; `pull` brings back one
            album without copying the whole library.
          '';
        };

        target = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "/home/sam/Voice";
          description = ''
            Local folder that pulled files are copied into.

            A plain local path. It must be the *same* folder the sync pair
            pushes from, because the path below it is kept exactly. Anywhere
            else, and the pair pushes a second copy of everything you pull back
            up under the wrong prefix.
          '';
        };

        subdir = lib.mkOption {
          type = lib.types.str;
          default = "Music";
          description = ''
            Subfolder of the source that `pull` lists, kept in the path.

            The roots hold more than music (Production, Sound), and listing all
            of it would make the picker useless. The path from the root is
            kept, so a pulled file lands at `Music/Artists/…`, not `Artists/…`.
          '';
        };
      };

      healthPath = lib.mkOption {
        type = lib.types.str;
        default = "${cfg.statePath}/music-health.json";
        description = "The last `sm music health check-songs` report, as JSON.";
      };

      deepCachePath = lib.mkOption {
        type = lib.types.str;
        default = "${cfg.statePath}/music-deep.json";
        description = ''
          What `check-songs --deep` has already decoded, and what it found.

          Keyed on each file's modification time, so a rerun only decodes new
          or changed files instead of the whole library.
        '';
      };

      deepJobs = lib.mkOption {
        type = lib.types.int;
        default = 4;
        description = ''
          How many files `check-songs --deep` decodes at once.

          Decoding runs on the machine holding the files, so this scales with
          its cores. Lower it if that machine should not run at full load.
        '';
      };

      minDuration = lib.mkOption {
        type = lib.types.int;
        default = 30;
        description = ''
          Tracks shorter than this many seconds are reported as too short.

          A download that stopped early is the usual cause. Interludes and
          skits are the usual false alarm, which is why `check-songs` only
          reports them and never deletes.
        '';
      };

      mpd = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Read the library from MPD instead of walking the filesystem.

            MPD has already read every tag, so matching uses what the *file*
            says, not what its name implies. A file MPD could not decode shows
            up with no duration and no format: a free corruption check.

            The `artistsPath` option is still required: MPD knows what you own
            but not where a new file should go (its `config` command is refused
            over TCP). If MPD does not answer, `sm` warns and falls back to the
            filesystem scan.
          '';
        };

        host = lib.mkOption {
          type = lib.types.str;
          default = "127.0.0.1";
          example = "100.64.0.13";
          description = "Address of the MPD server that indexes this library.";
        };

        port = lib.mkOption {
          type = lib.types.port;
          default = 6600;
          description = "MPD's port.";
        };

        password = lib.mkOption {
          type = lib.types.str;
          default = "";
          description = "MPD password, if it wants one. Empty means none.";
        };

        timeout = lib.mkOption {
          type = lib.types.int;
          default = 120;
          description = ''
            Seconds to wait for MPD before giving up.

            Also the longest wait for an MPD update to finish. It is an upper
            limit, not a delay. Keep it generous: the library comes back as one
            big reply (3400 songs from a phone over Tailscale take about 35
            seconds), and a cut-off reply looks like a smaller library, not an
            error.

            It also stops a silent MPD from hanging a search: /dev/tcp is a
            bash redirect, so nothing else can time it out.
          '';
        };

        stripPrefix = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "Artists";
          description = ''
            Leading folder to cut from MPD's paths to match `artistsPath`.

            MPD gives paths relative to its `music_directory`, often one level
            above the artist tree (`…/Music` vs `…/Music/Artists`), so each
            path starts with an extra `Artists/`.

            Left empty, `sm` guesses: if MPD's paths start with the last folder
            of `artistsPath`, that folder is the prefix. Set this only when the
            guess is wrong.
          '';
        };
      };

      youtube = {
        playerClients = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ "web_embedded" "tv" "android_vr" "web" ];
          description = ''
            The YouTube player clients yt-dlp may use, in order.

            Set here because yt-dlp's own default breaks now and then: YouTube
            blocks one client at a time, and every download then fails with
            HTTP 403. Changing this list is the quick fix, with no need to wait
            for a new yt-dlp.
          '';
        };

        format = lib.mkOption {
          type = lib.types.str;
          default = "opus";
          example = "m4a";
          description = ''
            Audio format to save YouTube downloads in.

            Passed to `yt-dlp --audio-format`. "best" keeps what YouTube sent
            without re-encoding; "opus" is what YouTube usually sends anyway,
            so it costs nothing and gives a fixed file extension.
          '';
        };

        searchLimit = lib.mkOption {
          type = lib.types.int;
          default = 10;
          description = ''
            How many YouTube results to fetch alongside Deezer's.

            Smaller than `searchLimit`: YouTube is the fallback, and its long
            tail of lyric videos and live uploads is noise.
          '';
        };
      };

      arl = lib.mkOption {
        type = lib.types.str;
        description = ''
          Deezer login cookie (ARL) that deemix signs in with.

          Written into this module's own deemix folder, not shared with
          `modules/home-manager/apps/deemix`: deemix rewrites `.arl` itself
          after logging in, and the two would fight over one file.

          It stops working after a few months, or when Deezer ends the
          session: downloads then fail and `sm music lists login` says so.
          Run `matrix vault create-key deezer`, paste the new `arl` cookie
          value from your signed-in browser and rebuild.

          Private: set it in the host file from the vault.
        '';
      };

      playlistsPath = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "/home/riley/Storage/Voice/Music/playlists";
        description = ''
          Folder of MPD playlists (.m3u) beside the library.

          The Deezer lists are written here, one "(deezer) <name>.m3u" per
          playlist, and so is a Deezer playlist installed from its link
          (`sm music install`, the music room), under the same name. The
          mirror keeps the phone's own playlists here as a backup. Entries
          name songs from the folder above `artistsPath`
          ("Artists/<artist>/<album>/<file>"), as MPD does. Empty: no
          playlists are written or kept.

          A location like `artistsPath`, so a machine that installs into
          another one's library writes its playlists there too. The lists
          and the mirror need it on this machine.
        '';
      };

      lists = {
        enable = lib.mkEnableOption "installing the Deezer account's own lists, every `interval`";

        playlists = lib.mkOption {
          type = lib.types.enum [ "all" "own" "none" ];
          default = "all";
          description = ''
            Which of the account's playlists to install.

            "all" is every playlist in its library, the ones it made and the
            ones it added from others; "own" only the ones it made.
          '';
        };

        lovedTracks = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Install the account's loved tracks (the heart).";
        };

        albums = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Install the account's favourite albums, whole.";
        };

        exclude = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "Workout mix" "1479458365" ];
          description = ''
            Playlists and albums to leave out, by name or Deezer id.

            Case does not matter. The loved tracks are "Loved tracks".
          '';
        };

        interval = lib.mkOption {
          type = lib.types.str;
          default = "30min";
          description = ''
            How often the lists are read (a systemd time span).

            A run that finds nothing new costs one Deezer request per list
            and downloads nothing.
          '';
        };

        batch = lib.mkOption {
          type = lib.types.ints.positive;
          default = 50;
          description = ''
            Most songs downloaded in one run; the rest come in the next runs.

            Keeps one run short, so a link posted to the music room is not
            stuck behind a first sync of a thousand songs.
          '';
        };

        playlistFiles = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Write each Deezer playlist as an MPD playlist in `playlistsPath`.

            The loved tracks too, each named "(deezer) <name>.m3u". A song is
            listed once it is in the library. A playlist removed from Deezer
            has its file removed too; the songs stay.
          '';
        };
      };

      mirror = {
        enable = lib.mkEnableOption "keeping a copy of the library on a phone, the same as the library";

        target = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "ssh://u0_a355@100.64.0.13:2422/storage/ABCD-1234/Music/Artists";
          description = ''
            The phone's copy of the artist folder (same forms as
            `artistsPath`).

            Runs on the machine that holds the library: `artistsPath` must
            be a local path there. Songs only the phone has are deleted
            there when the library dropped them, and copied into the
            library when they are new on the phone.

            The first run waits for `sm music mirror run --first`, which
            `scripts/setup-music-repair.sh` runs after tidying the library,
            so the phone is never made to match a library not yet checked.
          '';
        };

        playlistsPath = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "ssh://u0_a355@100.64.0.13:2422/storage/ABCD-1234/Music/playlists";
          description = ''
            The phone's MPD playlist folder (its playlist_directory).

            Its playlists stay the phone's own: they are copied to
            `playlistsPath` as a backup, and an entry naming a song that has
            moved is pointed at where it is now. The "(deezer) …" playlists
            go the other way. Empty: playlists are left alone.
          '';
        };

        interval = lib.mkOption {
          type = lib.types.str;
          default = "15min";
          description = ''
            How often to look at the phone (a systemd time span).

            An install on this machine starts a run at once as well. A run
            with the phone away, or not on Wi-Fi, ends after one SSH attempt.
          '';
        };

        termux = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Ask the phone for its Wi-Fi and battery before copying.

            Read from Android's own files over SSH (no Termux:API app
            needed); `wifiOnly` and `minBattery` need it.
          '';
        };

        wifiOnly = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Copy only while the phone is on Wi-Fi (needs `termux`).

            A song is 20–50 MB. Checked before every half gigabyte, so a phone
            that leaves the house stops the copy.
          '';
        };

        minBattery = lib.mkOption {
          type = lib.types.ints.unsigned;
          default = 20;
          description = ''
            Lowest battery percent the phone may copy at, unless charging.

            Needs `termux`. 0: no limit.
          '';
        };

        maxDelete = lib.mkOption {
          type = lib.types.ints.unsigned;
          default = 50;
          description = ''
            Most songs one run may delete from the phone.

            A run that would delete more deletes none and says so; nothing is
            deleted either when the library has shrunk below half of what it
            was. `sm music mirror run --max-delete <n>` lets one run do more.
          '';
        };

        compareEvery = lib.mkOption {
          type = lib.types.ints.positive;
          default = 21600;
          description = ''
            Seconds between byte-by-byte comparisons of a slice of the songs.

            Size and time catch a cut-off copy; only reading both copies
            catches one damaged in place. Each comparison takes the songs
            compared longest ago, so the whole library comes round in turn.
          '';
        };

        compareMegabytes = lib.mkOption {
          type = lib.types.ints.unsigned;
          default = 8192;
          description = ''
            Megabytes each comparison reads.

            The phone reads them all. 8 GB every 6 hours goes round a 90 GB
            library in about three days. 0: never, except
            `sm music mirror check`.
          '';
        };

        mpd = {
          host = lib.mkOption {
            type = lib.types.str;
            default = "";
            example = "100.64.0.13";
            description = ''
              The phone's MPD, told to look for new songs after a copy.
              Empty: not told (it finds them at its next update).
            '';
          };

          port = lib.mkOption {
            type = lib.types.port;
            default = 6600;
            description = "Port of the phone's MPD.";
          };

          password = lib.mkOption {
            type = lib.types.str;
            default = "";
            description = "Password of the phone's MPD, if it wants one.";
          };
        };
      };

      room = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Run a bot that installs music links posted to a Matrix room.

            Each Deezer or YouTube link an owner posts goes to
            `sm music install`; `search <words>` lists what there is, and a
            song's name (`get <artist - song>`) installs the closest match,
            from Deezer, or YouTube when Deezer has nothing close. The agent
            tools ask it the same way. The bot runs here, next to `sm`,
            because `sm` knows where music goes. It logs in as a normal user
            and only dials out, so the homeserver can be on another machine.
          '';
        };

        homeserver = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "http://100.64.0.12:8008";
          description = ''
            Base URL of the Matrix homeserver to log in to.

            Usually another machine's address, not localhost.
          '';
        };

        login = lib.mkOption {
          type = lib.types.str;
          default = "musicbot";
          description = ''
            User name (localpart) of the bot's Matrix account.

            The account must already exist; register it with
            `services.synapse.extraUsers` on the Synapse host.
          '';
        };

        password = lib.mkOption {
          type = lib.types.str;
          default = "";
          description = "Password of the bot's Matrix account. Private: set it in the host file from the vault.";
        };

        name = lib.mkOption {
          type = lib.types.str;
          default = "Music";
          description = ''
            Name given to the room when the bot creates it.

            The room is created once and its id kept in `statePath`, so
            changing this later renames nothing.
          '';
        };

        owners = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "@riley:mjolnir.example.ts.net" ];
          description = ''
            Matrix IDs invited to the room; only their links are installed.

            Anyone else's message is logged and ignored, so a stranger cannot
            make this machine download whatever they paste.
          '';
        };

        statePath = lib.mkOption {
          type = lib.types.str;
          default = "${config.home.homeDirectory}/.local/state/matrix/storage-manager/music-room.json";
          description = ''
            File that keeps the room id and sync token.

            Losing it makes the bot create a second room instead of rejoining
            the first.
          '';
        };

        installTimeout = lib.mkOption {
          type = lib.types.int;
          default = 1800;
          description = ''
            Seconds to let one install run before killing it.

            Generous, since an artist link is many albums; it only stops a
            stuck download from blocking the room forever.
          '';
        };

        replyLines = lib.mkOption {
          type = lib.types.int;
          default = 0;
          example = 8;
          description = ''
            How many last lines of `sm` output to post back; 0 means all.

            The default, 0, posts everything, so a failure can be read in the
            room without opening the journal. Set a small number if the room is
            mostly read on a phone. A reply is always kept under Matrix's event
            size limit by dropping its start, since failures show at the end.
          '';
        };

        maxLinks = lib.mkOption {
          type = lib.types.int;
          default = 4;
          example = 1;
          description = ''
            Most links installed from one message; 0 means no limit.

            For a message with more, the bot says so in the room and takes the
            first ones. It stops a pasted page of text from turning every URL
            in it into a download.
          '';
        };
      };
    };
  };

  config = {
    home.packages = [ sm ];

    assertions = [
      {
        assertion = !music.room.enable || music.room.homeserver != "";
        message = "services.storage-manager.music.room.homeserver must be set when the room is enabled.";
      }
      {
        assertion = !music.room.enable || music.room.owners != [ ];
        message = "services.storage-manager.music.room.owners must name at least one Matrix ID, or the room would act on anyone's links.";
      }
      {
        assertion = !music.room.enable || music.room.password != "";
        message = "services.storage-manager.music.room.password is empty — set it in the host file from the vault (the bot's Matrix account's password).";
      }
      {
        assertion = !(mirror.enable || lists.enable) || lib.hasPrefix "/" music.artistsPath;
        message = "services.storage-manager.music.mirror and .lists run on the machine that holds the library, so music.artistsPath must be a local path here (it is \"${music.artistsPath}\").";
      }
      {
        assertion = !mirror.enable || mirror.target != "";
        message = "services.storage-manager.music.mirror.target must name the phone's artist folder when the mirror is on.";
      }
      {
        assertion = !(mirror.enable && mirror.playlistsPath != "") || music.playlistsPath != "";
        message = "services.storage-manager.music.mirror.playlistsPath needs music.playlistsPath: the local folder the phone's playlists are kept in.";
      }
    ];

    # The phone's copy: a look every `interval`, and at once after an install
    # here (sm starts this unit). Idle I/O and low priority, because a first
    # run or a byte-by-byte comparison reads the whole library.
    systemd.user.services.${mirrorUnit} = lib.mkIf mirror.enable {
      Unit = {
        Description = "Copy new and changed music to the phone";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${sm}/bin/sm music mirror run";
        SyslogIdentifier = mirrorUnit;
        Nice = 10;
        IOSchedulingClass = "idle";
        # A first copy of 90 GB over Wi-Fi takes hours, not minutes.
        TimeoutStartSec = "12h";
      };
    };
    systemd.user.timers.${mirrorUnit} = lib.mkIf mirror.enable {
      Unit.Description = "Look at the phone's copy of the music every ${mirror.interval}";
      Timer = {
        OnBootSec = "5min";
        OnUnitActiveSec = mirror.interval;
      };
      Install.WantedBy = [ "timers.target" ];
    };

    systemd.user.services.matrix-storage-manager-music-lists = lib.mkIf lists.enable {
      Unit = {
        Description = "Install new songs from the Deezer account's lists";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Service = {
        Type = "oneshot";
        ExecStart = "${sm}/bin/sm music lists sync";
        SyslogIdentifier = "matrix-storage-manager-music-lists";
        Nice = 10;
        # `batch` downloads at most; this only stops one stuck for good.
        TimeoutStartSec = "3h";
      };
    };
    systemd.user.timers.matrix-storage-manager-music-lists = lib.mkIf lists.enable {
      Unit.Description = "Read the Deezer account's lists every ${lists.interval}";
      Timer = {
        OnBootSec = "10min";
        OnUnitActiveSec = lists.interval;
      };
      Install.WantedBy = [ "timers.target" ];
    };

    systemd.user.services.matrix-storage-manager-music-room = lib.mkIf music.room.enable {
      Unit = {
        Description = "Music room: install Deezer and YouTube links posted to Matrix";
        After = [ "network-online.target" ];
        Wants = [ "network-online.target" ];
      };
      Install.WantedBy = [ "default.target" ];
      Service = {
        Type = "simple";
        ExecStart = "${roomPython}/bin/python3 ${roomSrc}/bot.py ${roomConfig}";
        # bot.py imports matrix_client from beside itself.
        Environment = [ "PYTHONPATH=${roomSrc}" ];
        SyslogIdentifier = "matrix-storage-manager-music-room";
        # The homeserver may be down, asleep, or across a tailnet that has not
        # come up yet; none of that should need a hand to recover from.
        Restart = "on-failure";
        RestartSec = "30s";
      };
    };

    # deemix finds this folder through DEEMIX_DATA_DIR, which `sm` sets.
    # The files are copied, not linked from the store (home.file), because
    # deemix rewrites .arl and config.json itself and needs them writable.
    home.activation.storage-managerDeemix = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      install -d -m 700 ${lib.escapeShellArg "${cfg.statePath}/deemix"}
      install -d -m 755 ${lib.escapeShellArg music.stagingPath}
      install -m 600 ${deemixConfig} ${lib.escapeShellArg "${cfg.statePath}/deemix/config.json"}
      install -m 600 /dev/null ${lib.escapeShellArg "${cfg.statePath}/deemix/.arl"}
      printf '%s' ${lib.escapeShellArg music.arl} > ${lib.escapeShellArg "${cfg.statePath}/deemix/.arl"}
    '';
  };
}
