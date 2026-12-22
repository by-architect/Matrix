# list-script — the shell script behind `lx` (and so ls, l, la, ll, lt).
#
# Lists folders newest first, and archives and torrents from their index,
# without unpacking or downloading. zsh/default.nix builds it with mkApp.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # lx — one listing command behind ls / l / la / ll / lt.
  #
  # The aliases pass a mode and nothing else, so every listing in the shell
  # goes through the same argument handling and the same three rules:
  #
  #   newest first    every mode sorts on mtime descending, because the file
  #                   you want is almost always the one you just touched
  #   look inside     an archive argument is listed from its index rather than
  #                   shown as one opaque line, without unpacking anything
  #   torrents too    a .torrent or magnet is a listing question as well, and
  #                   answering it should not mean starting a download
  #
  # Mode comes first and is supplied by the alias; everything after it is the
  # user's, and is forwarded to eza untouched.
  # ---------------------------------------------------------------------------

  # How long to wait for magnet metadata to arrive from the swarm. A magnet
  # carries no file list — it has to be fetched over DHT before there is
  # anything to print, and that is the one thing here that can hang.
  LX_MAGNET_TIMEOUT="''${LX_MAGNET_TIMEOUT:-60}"

  # Trackers to ask alongside DHT. A magnet whose swarm is small can take
  # minutes to resolve on DHT alone, and these are the open trackers most
  # public torrents already list.
  LX_TRACKERS="''${LX_TRACKERS:-udp://tracker.opentrackr.org:1337/announce,udp://open.demonii.com:1337/announce,udp://tracker.torrent.eu.org:451/announce}"

  usage() { help_output; }

  lower() { printf '%s' "''${1,,}"; }

  # --- what kind of thing is this argument ------------------------------------

  is_magnet() {
    case "$1" in
      magnet:?*) return 0 ;;
    esac
    return 1
  }

  is_torrent() {
    case "$(lower "$1")" in
      *.torrent) return 0 ;;
    esac
    return 1
  }

  # Extensions 7z can read an index out of. Deliberately a list rather than
  # "ask 7z and see if it fails": running 7z over every argument would mean
  # spawning a process per file just to list a directory.
  is_archive() {
    case "$(lower "$1")" in
      *.7z | *.zip | *.rar | *.tar | *.tgz | *.tbz | *.tbz2 | *.txz | *.tzst \
      | *.gz | *.bz2 | *.xz | *.zst | *.lz4 | *.lzma | *.cab | *.iso | *.wim \
      | *.arj | *.cpio | *.deb | *.rpm | *.dmg | *.msi | *.apk | *.jar | *.war \
      | *.epub | *.whl | *.crx | *.vhd | *.vhdx | *.squashfs | *.img | *.qcow2)
        return 0
        ;;
    esac
    return 1
  }

  # A tar inside a compressor. 7z sees only the outer layer and reports a
  # single `foo.tar` entry, which is never the question being asked — these
  # get decompressed to stdout and listed as a tar instead.
  is_compound_tar() {
    case "$(lower "$1")" in
      *.tar.gz | *.tgz | *.tar.bz2 | *.tbz | *.tbz2 | *.tar.xz | *.txz \
      | *.tar.zst | *.tzst | *.tar.lz4 | *.tar.lzma)
        return 0
        ;;
    esac
    return 1
  }

  # --- archives ---------------------------------------------------------------

  # One row per entry: modified US size US is-dir US path
  #
  # Parsed from `7z l -slt`, the machine-readable listing, rather than the
  # human table: the table's columns shift with the widest value in them, so
  # anything reading it by character position breaks on the first long
  # filename. -slt is one `Key = value` per line and does not move.
  #
  # Fields are joined on US (0x1f), never TAB, for the reason the printer
  # library gives: TAB is an IFS *whitespace* character, so `read` collapses
  # runs of it and silently drops empty fields. That is not hypothetical here
  # — .7z emits no `Folder =` line at all, so that field is empty for every
  # entry, and on TAB the empty field vanished and took the filename's column
  # with it. Every name printed blank.
  _archive_entries_awk() {
    awk '
      /^----------$/ { inlist = 1; next }
      inlist == 0 { next }
      /^Path = / { flush(); path = substr($0, 8); next }
      /^Folder = / { folder = substr($0, 10); next }
      /^Attributes = / { attr = substr($0, 14); next }
      /^Size = / { size = substr($0, 8); next }
      /^Modified = / { modified = substr($0, 12); next }
      END { flush() }
      # Which entries are directories is spelled two different ways depending
      # on the format: zip and tar carry `Folder = +`, .7z carries only a D in
      # the attribute bits. Normalise both to one flag here so the caller does
      # not have to know which archive it is reading.
      function isdir() {
        if (folder == "+") return 1
        if (attr ~ /^D/) return 1
        return 0
      }
      function flush() {
        # tar names every entry relative to an archive root it also lists as
        # "."; strip the prefix and drop the root, or every path in a .tar.gz
        # reads two characters further right than the same path in a .zip.
        sub(/^\.\//, "", path)
        if (path != "" && path != ".") {
          printf "%s\037%s\037%s\037%s\n",
            (modified == "" ? "-" : modified),
            (size == "" ? "0" : size),
            isdir(), path
        }
        path = ""; folder = ""; attr = ""; size = ""; modified = ""
      }
    '
  }

  # -p "" so a header-encrypted archive fails instead of stopping to prompt.
  # Without it `ll secret.zip` hangs on a password question that looks like the
  # shell has frozen.
  archive_entries() {
    local file="$1"
    if is_compound_tar "$file"; then
      7z x -so -p "" -- "$file" 2>/dev/null | 7z l -slt -si -ttar 2>/dev/null | _archive_entries_awk
    else
      7z l -slt -p "" -- "$file" 2>/dev/null | _archive_entries_awk
    fi
  }

  list_archive() {
    local file="$1"
    local -a rows=()
    local row modified size isdir path

    while IFS= read -r row; do
      [ -n "$row" ] || continue
      rows+=("$row")
    done < <(archive_entries "$file" | sort -r -t $'\x1f' -k1,1)

    if [ "''${#rows[@]}" -eq 0 ]; then
      warn "lx: could not read an index out of $file"
      note "it may be encrypted, truncated, or not actually an archive"
      return 1
    fi

    local total=0 files=0 dirs=0
    table_begin "$(basename -- "$file")"
    table_columns modified size name
    table_align l r l
    for row in "''${rows[@]}"; do
      IFS=$'\x1f' read -r modified size isdir path <<< "$row"
      if [ "$isdir" = "1" ]; then
        dirs=$((dirs + 1))
        table_row "$(cell dim "$modified")" "$(cell dim "-")" "$(cell accent "$path/")"
      else
        files=$((files + 1))
        # Guard the arithmetic: 7z leaves Size empty for some entry types and
        # a non-numeric value here would abort the whole listing under set -e.
        case "$size" in
          ''' | *[!0-9]*) ;;
          *) total=$((total + size)) ;;
        esac
        table_row "$(cell dim "$modified")" "$(human_bytes "$size")" "$path"
      fi
    done
    table_end
    note "$files file$([ "$files" = 1 ] || echo s), $dirs director$([ "$dirs" = 1 ] && echo y || echo ies), $(human_bytes "$total") uncompressed"
  }

  # --- torrents ---------------------------------------------------------------

  # One TSV row per file: idx <TAB> size <TAB> path
  _torrent_entries_awk() {
    awk '
      /^Files:/ { inlist = 1; next }
      inlist == 0 { next }
      /^idx\|/ { next }
      /^===/ { next }
      /^---/ { next }
      /^ *[0-9]+\|/ {
        if (path != "") emit()
        i = index($0, "|")
        idx = substr($0, 1, i - 1); path = substr($0, i + 1)
        gsub(/^ +| +$/, "", idx)
        next
      }
      /^ *\|/ {
        i = index($0, "|")
        size = substr($0, i + 1)
        gsub(/^ +| +$/, "", size)
        next
      }
      END { if (path != "") emit() }
      # aria2 renders a size as "1.2GiB (1,234,567,890)". Keep the exact byte
      # count from the parentheses and let the caller format it, so torrent
      # sizes print the same way archive sizes do.
      function bytes_of(s,   t) {
        if (match(s, /\([0-9,]+\)/)) {
          t = substr(s, RSTART + 1, RLENGTH - 2)
          gsub(/,/, "", t)
          return t
        }
        return ""
      }
      # US rather than TAB, for the same reason the archive parser uses it:
      # bytes_of returns empty when aria2 prints a size with no parenthesised
      # byte count, and an empty TAB-joined field would take the path with it.
      function emit() {
        printf "%s\037%s\037%s\n", idx, bytes_of(size), path
        path = ""; size = ""
      }
    '
  }

  # A torrent has no per-file mtime — BitTorrent metadata carries one creation
  # date for the whole torrent and nothing per entry — so these stay in index
  # order rather than being sorted like the other listings.
  render_torrent() {
    local torrent="$1" title="$2"
    local -a rows=()
    local row idx size path name

    while IFS= read -r row; do
      [ -n "$row" ] || continue
      rows+=("$row")
    done < <(aria2c -S "$torrent" 2>/dev/null | _torrent_entries_awk)

    if [ "''${#rows[@]}" -eq 0 ]; then
      warn "lx: no file list in $title"
      return 1
    fi

    name="$(aria2c -S "$torrent" 2>/dev/null | awk -F': ' '/^Name: /{print $2; exit}')"
    [ -n "$name" ] || name="$title"

    table_begin "$name"
    table_columns "#" size path
    table_align r r l
    local total=0
    for row in "''${rows[@]}"; do
      IFS=$'\x1f' read -r idx size path <<< "$row"
      case "$size" in
        ''' | *[!0-9]*) ;;
        *) total=$((total + size)) ;;
      esac
      table_row "$(cell accent "$idx")" "$(human_bytes "$size")" "$path"
    done
    table_end
    note "''${#rows[@]} file$([ "''${#rows[@]}" = 1 ] || echo s), $(human_bytes "$total") — torrents carry no per-file dates, so this is index order"
  }

  list_torrent() { render_torrent "$1" "$(basename -- "$1")"; }

  # A magnet is only an info hash: the file list has to be fetched from the
  # swarm first. --bt-metadata-only stops at the metadata and never starts the
  # download, which is the whole point of listing one.
  list_magnet() {
    local magnet="$1" tmpd torrent
    tmpd="$(mktemp -d)"

    note "fetching metadata (up to ''${LX_MAGNET_TIMEOUT}s)…"
    timeout "$LX_MAGNET_TIMEOUT" aria2c \
      --bt-metadata-only=true \
      --bt-save-metadata=true \
      --bt-stop-timeout="$LX_MAGNET_TIMEOUT" \
      --bt-tracker="$LX_TRACKERS" \
      --enable-dht=true \
      --seed-time=0 \
      --quiet=true \
      --dir="$tmpd" \
      "$magnet" >/dev/null 2>&1 || true

    torrent="$(find "$tmpd" -name '*.torrent' -print -quit 2>/dev/null || true)"
    if [ -z "$torrent" ]; then
      rm -rf "$tmpd"
      fail "lx: no metadata for that magnet within ''${LX_MAGNET_TIMEOUT}s"
      note "the swarm may be dead, or raise LX_MAGNET_TIMEOUT and try again"
      return 1
    fi

    render_torrent "$torrent" "magnet"
    local rc=$?
    rm -rf "$tmpd"
    return "$rc"
  }

  # --- argument handling ------------------------------------------------------

  mode="''${1:-grid}"
  [ $# -gt 0 ] && shift

  # Help before anything else, so `ll --help` answers rather than listing a
  # directory that happens to be named like a flag.
  #
  # --help only, never -h: these commands stand in for ls, where -h has meant
  # human-readable sizes for thirty years, and eza gives it to --header.
  # Catching it here would break `ll -h` for everyone who types it by habit.
  for arg in "$@"; do
    case "$arg" in
      --help) usage; exit 0 ;;
    esac
  done

  depth=1
  if [ "$mode" = tree ] && [ $# -gt 0 ]; then
    case "$1" in
      ''' | *[!0-9]*) ;;
      *)
        # A bare number after `lt` is the depth. It is also a legal filename,
        # so when something is actually named that, say which reading was
        # taken rather than silently picking one — `lt 2` in a directory
        # holding a folder called 2 is otherwise baffling either way round.
        if [ -e "$1" ]; then
          note "lx: reading $1 as a depth; write ./$1 to list the entry by that name"
        fi
        depth="$1"
        shift
        ;;
    esac
  fi

  eza_args=(--icons)
  case "$mode" in
    grid) ;;
    # --git only in the long modes: it is a per-entry repository lookup, and
    # there is nowhere to show the result in a grid anyway.
    long) eza_args+=(-l --git) ;;
    grid-all) eza_args+=(-a) ;;
    long-all) eza_args+=(-al --git) ;;
    tree)
      eza_args+=(-a --tree)
      # Depth 0 means "no limit" — eza has no --level for that, so leave the
      # flag off entirely rather than passing a 0 it would reject.
      [ "$depth" -gt 0 ] && eza_args+=("--level=$depth")
      ;;
    *)
      fail "lx: unknown mode: $mode"
      exit 1
      ;;
  esac

  # Split the user's arguments into flags and targets, and notice whether they
  # asked for their own ordering. The newest-first default is a default, not a
  # policy: `ll -s size` should sort by size rather than be silently overridden.
  flags=()
  targets=()
  user_sort=0
  expect_value=0
  for arg in "$@"; do
    if [ "$expect_value" -eq 1 ]; then
      flags+=("$arg")
      expect_value=0
      continue
    fi
    case "$arg" in
      -s | --sort | --level)
        flags+=("$arg")
        user_sort=1
        expect_value=1
        ;;
      --sort=* | -r | --reverse)
        flags+=("$arg")
        user_sort=1
        ;;
      -*) flags+=("$arg") ;;
      *) targets+=("$arg") ;;
    esac
  done

  [ "$user_sort" -eq 0 ] && eza_args+=(--sort=modified --reverse)

  # --- dispatch ---------------------------------------------------------------

  # Targets that are not a plain path get their own renderer; everything else
  # goes to eza in one call, so a directory listing stays a single invocation.
  plain=()
  special=()
  for target in ''${targets[@]+"''${targets[@]}"}; do
    if is_magnet "$target"; then
      special+=("magnet:$target")
    elif [ -f "$target" ] && is_torrent "$target"; then
      special+=("torrent:$target")
    elif [ -f "$target" ] && is_archive "$target"; then
      special+=("archive:$target")
    else
      plain+=("$target")
    fi
  done

  # `eza --tree` with no path argument prints nothing at all: exit 0, empty
  # stdout, empty stderr. Naming the directory is the entire difference, so
  # tree mode always passes one rather than leaving `lt` silently blank.
  if [ "$mode" = tree ] && [ "''${#plain[@]}" -eq 0 ] && [ "''${#special[@]}" -eq 0 ]; then
    plain=(".")
  fi

  status=0

  # Nothing special named: the ordinary case, and it should behave exactly as
  # the eza alias it replaced.
  if [ "''${#special[@]}" -eq 0 ]; then
    exec eza "''${eza_args[@]}" ''${flags[@]+"''${flags[@]}"} ''${plain[@]+"''${plain[@]}"}
  fi

  if [ "''${#plain[@]}" -gt 0 ]; then
    eza "''${eza_args[@]}" ''${flags[@]+"''${flags[@]}"} "''${plain[@]}" || status=1
    printf '\n'
  fi

  first=1
  for entry in "''${special[@]}"; do
    [ "$first" -eq 1 ] || printf '\n'
    first=0
    case "$entry" in
      magnet:*) list_magnet "''${entry#magnet:}" || status=1 ;;
      torrent:*) list_torrent "''${entry#torrent:}" || status=1 ;;
      archive:*) list_archive "''${entry#archive:}" || status=1 ;;
    esac
  done

  exit "$status"
''
