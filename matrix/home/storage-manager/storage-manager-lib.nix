# storage-manager-lib — shared `sm` helpers that are not about music.
# Every path `sm` takes is a "location": a local path, user@host:/path or
# ssh://user@host:port/path. These functions read and write all three alike.
# Returns bash functions; default.nix adds them to `sm` before the commands.
{ ... }:

''

  # --- locations --------------------------------------------------------------
  #
  # A location is one of three things:
  #
  #     /home/sam/Music                              a local path
  #     riley@100.64.0.12:/home/riley/…/Artists    scp form, port 22
  #     ssh://u0_a123@100.64.0.13:8022/storage/…     URI form, any port
  #
  # The scp form is what a person types and what rsync already takes, so it
  # stays the common case. It has nowhere to put a port, though, and this fleet
  # has hosts that are not on 22 — logos answers on 8022 — so the URI form is
  # accepted for those. Same syntax git uses for the same reason.
  #
  # One string rather than a { host, port, path } attrset because it survives
  # being put in a Nix option, an environment variable and an rsync argument
  # without being taken apart and rebuilt at every step.

  sm_loc_remote() {
    case "$1" in
      ssh://*) return 0 ;;
      /*) return 1 ;;
      *:*) return 0 ;;
      *) return 1 ;;
    esac
  }

  # Everything between "ssh://" and the first "/": "u0_a123@100.64.0.13:8022".
  sm_loc_authority() {
    local rest="''${1#ssh://}"
    printf '%s' "''${rest%%/*}"
  }

  sm_loc_host() {
    local auth
    case "$1" in
      ssh://*)
        auth="$(sm_loc_authority "$1")"
        # No port leaves the authority untouched, since there is no ":" to cut
        # at. IPv6 literals are not handled; nothing in this fleet uses one.
        printf '%s' "''${auth%:*}"
        ;;
      *) printf '%s' "''${1%%:*}" ;;
    esac
  }

  # The port, or "" for the default. Only the URI form can carry one.
  sm_loc_port() {
    local auth
    case "$1" in
      ssh://*)
        auth="$(sm_loc_authority "$1")"
        case "$auth" in
          *:*) printf '%s' "''${auth##*:}" ;;
          *) printf '%s' "" ;;
        esac
        ;;
      *) printf '%s' "" ;;
    esac
  }

  sm_loc_path() {
    local rest
    case "$1" in
      ssh://*)
        rest="''${1#ssh://}"
        case "$rest" in
          # The path in a URI is written without its leading slash relative to
          # the authority, so it is put back here: everything after the first
          # "/" is an absolute path on the far side.
          */*) printf '%s' "/''${rest#*/}" ;;
          *) printf '%s' "/" ;;
        esac
        ;;
      /*) printf '%s' "$1" ;;
      *:*) printf '%s' "''${1#*:}" ;;
      *) printf '%s' "$1" ;;
    esac
  }

  # The ssh command for one location: the shared options plus its own port.
  #
  # Left in a global array rather than returned, because bash cannot return an
  # array and joining it into a string would lose the quoting that keeps a
  # multi-word option one argument.
  SM_LOC_SSH=()
  sm_loc_ssh_cmd() {
    local port
    port="$(sm_loc_port "$1")"
    SM_LOC_SSH=( "''${SM_SSH[@]}" )
    [ -n "$port" ] && SM_LOC_SSH+=( -p "$port" )
    return 0
  }

  # Single-quote a string for a shell that is not this one.
  #
  # Not printf %q: that emits bash's $'...' form for anything interesting, and
  # the remote end runs the login shell of whoever owns that account, which is
  # not necessarily bash. POSIX single-quoting is understood everywhere.
  sm_q() {
    local s="$1"
    printf "'%s'" "''${s//\'/\'\\\'\'}"
  }

  # Run one command string at a location.
  #
  # ssh concatenates its command arguments and hands the result to the remote
  # shell, so a location's command is built as one already-quoted string; the
  # local branch runs it through `bash -c` for exactly the same semantics. That
  # symmetry is the point — every caller below writes one command and stops
  # caring where it runs.
  #
  # Both branches read from /dev/null, and that is not a detail. ssh forwards
  # its own stdin to the remote command, so an ssh called from inside a
  # `while read` loop swallows the rest of the loop's input and the loop runs
  # exactly once — which is how installing four tracks picked in fzf silently
  # installs one. `sm_loc_put` cannot use ssh's own -n for this, because rsync
  # needs that stdin for its protocol, so the redirect belongs here.
  sm_loc_sh() {
    local loc="$1" script="$2"
    if sm_loc_remote "$loc"; then
      sm_loc_ssh_cmd "$loc"
      "''${SM_LOC_SSH[@]}" "$(sm_loc_host "$loc")" "$script" < /dev/null
    else
      bash -c "$script" < /dev/null
    fi
  }

  # sm_loc_sh, but the caller supplies stdin.
  #
  # Separate rather than a flag, because the /dev/null redirect in sm_loc_sh is
  # load-bearing — it is what stops ssh eating the input of a `while read` loop
  # around it. This one is for the opposite case: handing a long list to a
  # command on another host, which is the only way to pass thousands of paths
  # without running into the argument-length limit.
  sm_loc_sh_in() {
    local loc="$1" script="$2"
    if sm_loc_remote "$loc"; then
      sm_loc_ssh_cmd "$loc"
      "''${SM_LOC_SSH[@]}" "$(sm_loc_host "$loc")" "$script"
    else
      bash -c "$script"
    fi
  }

  # Is the location reachable, and is its path a directory?
  sm_loc_ok() {
    local loc="$1"
    sm_loc_sh "$loc" "test -d $(sm_q "$(sm_loc_path "$loc")")" >/dev/null 2>&1
  }

  # Immediate subdirectory names of <location path>[/<subpath>], one per line.
  #
  # A missing directory is not an error: it is the ordinary answer for an
  # artist who has nothing installed yet, and the caller wants an empty list
  # for that, not a failure.
  sm_loc_dirs() {
    local loc="$1" sub="''${2:-}" target
    target="$(sm_loc_path "$loc")"
    [ -n "$sub" ] && target="$target/$sub"
    sm_loc_sh "$loc" \
      "cd $(sm_q "$target") 2>/dev/null && find . -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null || true" \
      2>/dev/null || true
  }

  sm_loc_mkdir() {
    local loc="$1" sub="$2"
    SM_LOC_ERR=""
    SM_LOC_ERR="$(sm_loc_sh "$loc" "mkdir -p $(sm_q "$(sm_loc_path "$loc")/$sub")" 2>&1 >/dev/null)" || return 1
  }

  # Does <location path>/<subpath> already hold a file with this name?
  sm_loc_has() {
    local loc="$1" sub="$2" name="$3"
    sm_loc_sh "$loc" "test -e $(sm_q "$(sm_loc_path "$loc")/$sub/$name")" >/dev/null 2>&1
  }

  # Copy one local file into <location path>/<subpath>/.
  #
  # -s (--secluded-args) stops rsync handing the remote path to the remote
  # shell for a second round of expansion, which is what turns an album called
  # "Hell_ The Sequel (Deluxe)" into a syntax error rather than a directory.
  # Whatever went wrong in the last sm_loc_put or sm_loc_mkdir.
  #
  # These used to be called with their output thrown away, which turned "Host
  # key verification failed" into "could not write to <location>" — a message
  # that names the symptom and hides every possible cause. The error is kept
  # here so the caller can print the reason it actually failed.
  SM_LOC_ERR=""

  sm_loc_put() {
    local src="$1" loc="$2" sub="$3" dest
    SM_LOC_ERR=""
    dest="$(sm_loc_path "$loc")/$sub/"
    if sm_loc_remote "$loc"; then
      sm_loc_ssh_cmd "$loc"
      SM_LOC_ERR="$(rsync -a -s --mkpath -e "''${SM_LOC_SSH[*]}" \
        -- "$src" "$(sm_loc_host "$loc"):$dest" 2>&1 >/dev/null)" || return 1
    else
      mkdir -p "$dest" || return 1
      SM_LOC_ERR="$(rsync -a -s -- "$src" "$dest" 2>&1 >/dev/null)" || return 1
    fi
  }

  # Write stdin to <location path>/<name>, replacing what is there.
  #
  # Through a hidden name and a rename, so MPD or Syncthing never reads half
  # a file. Called with a here-string rather than at the end of a pipe: a
  # pipe would run it in a subshell, and SM_LOC_ERR would die there.
  sm_loc_write() {
    local loc="$1" name="$2" dir
    dir="$(sm_loc_path "$loc")"
    SM_LOC_ERR=""
    SM_LOC_ERR="$(sm_loc_sh_in "$loc" "mkdir -p $(sm_q "$dir") \
      && cat > $(sm_q "$dir/.$name.tmp") \
      && mv -f -- $(sm_q "$dir/.$name.tmp") $(sm_q "$dir/$name")" 2>&1 >/dev/null)" || return 1
  }

  # Pull many files from a location into a local root, keeping their paths.
  #
  # The list on stdin holds paths relative to the location's root, and rsync's
  # --files-from recreates exactly that structure under the destination —
  # "Music/Artists/Ceza/Suspus/x.flac" arrives at the same place below the
  # local root. That is the whole requirement, and it is why this is one rsync
  # with a file list rather than a loop of per-file copies: one connection, one
  # progress meter, and no path arithmetic to get wrong.
  # -r is spelled out even though -a already contains it, and that is not
  # redundant: --files-from switches recursion back off, and -a does not
  # override it. Without the explicit -r a directory in the list is created at
  # the destination and never descended into — rsync reports success, the album
  # folder appears, and it is empty.
  sm_loc_get_many() {
    local loc="$1" listfile="$2" dest="$3"
    SM_LOC_ERR=""
    mkdir -p "$dest" || return 1
    if sm_loc_remote "$loc"; then
      sm_loc_ssh_cmd "$loc"
      rsync -a -r --info=progress2 --files-from="$listfile" \
        -e "''${SM_LOC_SSH[*]}" \
        -- "$(sm_loc_host "$loc"):$(sm_loc_path "$loc")/" "$dest/"
    else
      rsync -a -r --info=progress2 --files-from="$listfile" \
        -- "$(sm_loc_path "$loc")/" "$dest/"
    fi
  }

  # Fold one directory into another at a location, and report how much would
  # not fit.
  #
  # `mv -n` throughout: a file whose name already exists at the destination is
  # left exactly where it is, never overwritten. This runs over a music library
  # that took years to collect, so the default failure mode is "did less than
  # you asked", and the count printed on stdout is what was left behind for a
  # person to look at.
  #
  # `force` is for when that leftover is simply the same track twice: it
  # deletes the source copy and keeps the one already at the destination. The
  # destination always wins, so nothing that is only in one place is ever lost.
  sm_loc_merge() {
    local loc="$1" from="$2" to="$3" force="''${4:-0}" root
    root="$(sm_loc_path "$loc")"
    sm_loc_sh "$loc" "
      src=$(sm_q "$root/$from")
      dst=$(sm_q "$root/$to")
      force=$(sm_q "$force")
      [ -d \"\$src\" ] || exit 1
      mkdir -p \"\$dst\" || exit 1
      cd \"\$src\" || exit 1
      find . -mindepth 1 -type d -printf '%P\0' | xargs -0 -r -I{} mkdir -p \"\$dst/{}\"
      find . -type f -printf '%P\0' | xargs -0 -r -I{} mv -n -- './{}' \"\$dst/{}\"
      find . -mindepth 1 -depth -type d -empty -delete
      left=\$(find . -type f | wc -l)
      if [ \"\$force\" = 1 ] && [ \"\$left\" -gt 0 ]; then
        cd .. || exit 1
        rm -rf -- \"\$src\"
        printf '%s' 0
        exit 0
      fi
      cd .. || exit 1
      [ \"\$left\" -eq 0 ] && rmdir \"\$src\" 2>/dev/null
      printf '%s' \"\$left\"
    "
  }

  # --- directory naming -------------------------------------------------------

  # A name that is safe as a directory on any filesystem here, matching what
  # deemix itself does: illegal characters become "_", which is why the library
  # already holds "AC_DC" and "Hell_ The Sequel (Deluxe)".
  sm_sanitize() {
    local s="$1"
    s="''${s//\//_}"
    s="''${s//\\/_}"
    s="''${s//:/_}"
    s="''${s//\*/_}"
    s="''${s//\?/_}"
    s="''${s//\"/_}"
    s="''${s//</_}"
    s="''${s//>/_}"
    s="''${s//|/_}"
    # A trailing dot or space is legal on ext4 and silently dropped almost
    # everywhere else, which makes one album resolve to two directories
    # depending on which machine created it.
    s="''${s%"''${s##*[! .]}"}"
    [ -n "$s" ] || s="_"
    printf '%s' "$s"
  }

  # Pick the directory a name belongs in: an existing one that means the same
  # thing, or the sanitized new name when there is none.
  #
  # Without this every small difference in spelling — case, an accent, a
  # trailing space — quietly becomes a second folder for one artist, which is
  # the mess this tool exists to stop making worse. The comparison is the same
  # keyify the duplicate check uses, so "Adrián Berenguer" and "Adrian
  # Berenguer" are one directory.
  #
  # Candidates arrive on stdin, one per line; one jq call decides, because the
  # candidate list is every artist in the library.
  sm_pick_dir() {
    local want="$1" hit
    hit="$(jq -R -r -s --arg want "$want" -f "$SM_JQ_PICK" 2>/dev/null || true)"
    if [ -n "$hit" ]; then printf '%s' "$hit"; else sm_sanitize "$want"; fi
  }

  # mm:ss from a whole number of seconds.
  sm_duration() {
    local total="''${1:-0}"
    printf '%d:%02d' $((total / 60)) $((total % 60))
  }
''
