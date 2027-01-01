# fct-scp — scp done by rsync over SSH (resumes, shows progress), with
# one log record. Returns the script text; transfer.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-scp — scp, executed by rsync over ssh.
  #
  # This is the least controversial substitution in fct: rsync over ssh does
  # everything scp does, resumes, and reports an aggregate percentage, which is
  # why upstream OpenSSH itself has been steering people away from the scp
  # protocol for years.
  #
  # Falls back to the real scp for -3 (relay through the local machine), -O
  # (force the legacy scp protocol), -s (force SFTP) and -R (remote-to-remote),
  # none of which rsync can express.
  #
  # Note that scp -l counts kilobits per second and rsync --bwlimit counts
  # kibibytes per second, so the value is divided by 8 on the way through.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="scp"

  declare -a ORIGINAL=("$@")
  declare -a OPERANDS=()
  declare -a FLAGS=()
  declare -a SSH_OPTS=()
  PORT=""
  RECURSIVE=0
  QUIET=0
  NATIVE_REASON=""
  END_OF_OPTS=0

  bail() {
    fct_fallback "$1" scp "''${ORIGINAL[@]}"
  }

  need_arg() {
    if [ "$1" -lt 2 ]; then
      bail "scp $2 needs an argument"
    fi
  }

  fct_expand_shorts "PiloScFJDX" "" "$@"
  set -- "''${FCT_ARGV[@]}"

  while [ $# -gt 0 ]; do
    arg="$1"

    if [ "$END_OF_OPTS" = 1 ]; then
      OPERANDS+=("$arg"); shift; continue
    fi

    case "$arg" in
      --) END_OF_OPTS=1; shift; continue ;;

      -r) RECURSIVE=1 ;;
      -p) FLAGS+=("--times" "--perms") ;;
      -C) FLAGS+=("--compress") ;;
      -q) QUIET=1 ;;
      -v) SSH_OPTS+=("-v") ;;
      -4) SSH_OPTS+=("-4") ;;
      -6) SSH_OPTS+=("-6") ;;
      -A) SSH_OPTS+=("-A") ;;

      -P) need_arg $# "$arg"; shift; PORT="$1" ;;
      -i) need_arg $# "$arg"; shift; SSH_OPTS+=("-i" "$1") ;;
      -F) need_arg $# "$arg"; shift; SSH_OPTS+=("-F" "$1") ;;
      -J) need_arg $# "$arg"; shift; SSH_OPTS+=("-J" "$1") ;;
      -c) need_arg $# "$arg"; shift; SSH_OPTS+=("-c" "$1") ;;
      -o) need_arg $# "$arg"; shift; SSH_OPTS+=("-o" "$1") ;;
      -l)
        need_arg $# "$arg"; shift
        FLAGS+=("--bwlimit=$(( ''${1%%.*} / 8 ))")
        ;;

      -3) NATIVE_REASON="scp -3 relays between two remote hosts through this one, which rsync cannot do" ;;
      -O) NATIVE_REASON="scp -O forces the legacy scp protocol, which is the thing rsync replaces" ;;
      -s) NATIVE_REASON="scp -s forces the SFTP protocol, which rsync does not speak" ;;
      -R) NATIVE_REASON="scp -R copies directly between two remote hosts, which rsync cannot do" ;;
      -S | -D | -X)
        need_arg $# "$arg"; shift
        NATIVE_REASON="scp $arg requires native scp"
        ;;
      -T | -B) NATIVE_REASON="scp $arg has no rsync equivalent" ;;
      -*) bail "scp $arg is not in fct's translation table" ;;

      *) OPERANDS+=("$arg") ;;
    esac
    shift
  done

  if [ "''${#OPERANDS[@]}" -lt 2 ]; then
    bail "scp needs a source and a destination"
  fi

  DEST="''${OPERANDS[-1]}"
  declare -a SOURCES=("''${OPERANDS[@]:0:''${#OPERANDS[@]}-1}")

  # Native scp still reports the original endpoints, including -3 and -R.
  # Defer the handoff until after option arguments have been separated.
  FCT_SOURCE="''${SOURCES[0]}"
  FCT_TARGET="$DEST"
  if [ -n "$NATIVE_REASON" ]; then bail "$NATIVE_REASON"; fi

  # "host:path" is remote; "./a:b" or "/tmp/x:y" is a local file whose name
  # happens to contain a colon, which scp distinguishes the same way — a colon
  # is only a host separator when it comes before any slash.
  is_remote_spec() {
    case "$1" in
      *:*)
        case "''${1%%:*}" in
          */*) return 1 ;;
          *) return 0 ;;
        esac
        ;;
    esac
    return 1
  }

  count_remote() {
    local n=0 p
    for p in "$@"; do
      if is_remote_spec "$p"; then n=$((n + 1)); fi
    done
    printf '%s\n' "$n"
  }

  REMOTE_SRC="$(count_remote "''${SOURCES[@]}")"
  REMOTE_DST="$(count_remote "$DEST")"
  if [ "$REMOTE_SRC" -gt 0 ] && [ "$REMOTE_DST" -gt 0 ]; then
    bail "both ends are remote, and rsync cannot copy from one host straight to another"
  fi

  if [ "$RECURSIVE" = 1 ]; then
    FLAGS+=("--recursive" "--links" "--times")
  fi

  declare -a SSH_ARGS=()
  if [ -n "$PORT" ]; then SSH_ARGS+=("-p" "$PORT"); fi
  if [ "''${#SSH_OPTS[@]}" -gt 0 ]; then SSH_ARGS+=("''${SSH_OPTS[@]}"); fi

  SSH_CMD="ssh"
  if [ "''${#SSH_ARGS[@]}" -gt 0 ]; then SSH_CMD="ssh ''${SSH_ARGS[*]}"; fi
  FLAGS+=("--rsh=$SSH_CMD")

  if [ "$QUIET" = 1 ]; then
    FLAGS+=("--quiet")
  else
    FLAGS+=("--info=progress2" "--outbuf=L" "--out-format=FCTFILE %f" "--stats")
  fi

  # --- destination shape -----------------------------------------------------
  #
  # Same trailing-slash question as cp, with the extra wrinkle that a remote
  # destination cannot simply be stat'ed. One short ssh round trip settles it,
  # which is worth it: getting this wrong turns `scp -r dir host:/new` into a
  # directory full of dir's contents rather than a copy of dir.

  dest_is_dir() {
    local hostpart pathpart
    if is_remote_spec "$DEST"; then
      # A dry run must not open a connection; assume the usual case (copying
      # into an existing remote directory) so the translation can still be
      # printed and asserted on offline.
      if fct_is_dry_run; then return 0; fi
      hostpart="''${DEST%%:*}"
      pathpart="''${DEST#*:}"
      # shellcheck disable=SC2029  # the remote path is meant to expand remotely
      ssh -o BatchMode=yes -o ConnectTimeout=10 "''${SSH_ARGS[@]}" \
        "$hostpart" "test -d '''${pathpart:-.}'" 2>/dev/null
      return $?
    fi
    [ -d "$DEST" ]
  }

  declare -a SRC_ARGS=()
  DST_ARG=""

  if dest_is_dir || [ "''${#SOURCES[@]}" -gt 1 ]; then
    for s in "''${SOURCES[@]}"; do
      SRC_ARGS+=("$(fct_strip_slash "$s")")
    done
    DST_ARG="$(fct_strip_slash "$DEST")/"
  else
    s="$(fct_strip_slash "''${SOURCES[0]}")"
    if [ -d "$s" ]; then
      SRC_ARGS=("$s/")
      DST_ARG="$(fct_strip_slash "$DEST")/"
    else
      SRC_ARGS=("$s")
      DST_ARG="$DEST"
    fi
  fi

  if fct_is_dry_run; then
    fct_dry_translated rsync "''${FLAGS[@]}" "''${SRC_ARGS[@]}" "$DST_ARG"
  fi

  fct_begin scp "''${SOURCES[0]}" "$DEST"

  set +e
  rsync "''${FLAGS[@]}" "''${SRC_ARGS[@]}" "$DST_ARG" 2>&1 | fct_cr_to_nl | fct_progress_rsync
  RC="''${PIPESTATUS[0]}"
  set -e

  read -r STAT_FILES STAT_BYTES < "$FCT_STATS_FILE" || true

  if [ "$RC" -eq 0 ]; then
    fct_finish_ok "''${STAT_FILES:-0}" "''${STAT_BYTES:-0}"
  else
    fct_finish_fail "Copying ''${SOURCES[0]} to $DEST over ssh failed; rsync exited $RC."
  fi
  exit "$RC"
''
