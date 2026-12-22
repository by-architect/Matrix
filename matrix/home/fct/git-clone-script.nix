# fct-git-clone — git clone with live progress and one log record.
# Nothing else about git changes. Returns the script text; transfer.nix builds it.
{ ... }:

''

  # ---------------------------------------------------------------------------
  # fct-git-clone — git clone, logged, with its progress fed into the same live
  # state file everything else in fct writes to.
  #
  # There is no substitution to make here and it is worth saying why plainly: a
  # clone is not a file transfer. git negotiates which objects the other end is
  # missing and receives a packfile over its own protocol, so neither rsync nor
  # aria2c can take part. What fct adds is visibility — the clone shows up in
  # `matrix status` while it runs and in `matrix log file` afterwards, next to
  # every other transfer on the machine.
  #
  # --progress is forced on because git only prints progress when stderr is a
  # terminal, and it is not one once this wrapper is reading it. Submodules get
  # a parallel fetch, which is the closest thing to a genuine speed-up available
  # here.
  #
  # Everything after `fct-git-clone` is passed through to git untouched.
  # ---------------------------------------------------------------------------

  FCT_SERVICE="git-clone"

  declare -a ARGS=("$@")
  declare -a POSITIONAL=()
  HAS_PROGRESS=0
  HAS_SUBMODULES=0
  END_OF_OPTS=0

  for arg in "$@"; do
    if [ "$END_OF_OPTS" = 1 ]; then
      POSITIONAL+=("$arg")
      continue
    fi
    case "$arg" in
      --) END_OF_OPTS=1 ;;
      --progress | --no-progress | -q | --quiet) HAS_PROGRESS=1 ;;
      --recurse-submodules | --recurse-submodules=* | --recursive) HAS_SUBMODULES=1 ;;
      -j | -j* | --jobs | --jobs=*) HAS_SUBMODULES=1 ;;  # already parallel
      -*) ;;
      *) POSITIONAL+=("$arg") ;;
    esac
  done

  if [ "''${#POSITIONAL[@]}" -eq 0 ]; then
    # No repository named: let git produce its own usage message.
    exec git clone "$@"
  fi

  URL="''${POSITIONAL[0]}"

  # Where git will put it, mirroring git's own rule: the last path component of
  # the URL with any .git suffix removed.
  if [ "''${#POSITIONAL[@]}" -ge 2 ]; then
    DEST="''${POSITIONAL[1]}"
  else
    DEST="''${URL##*/}"
    DEST="''${DEST%.git}"
    DEST="''${DEST%/}"
  fi

  if [ "$HAS_PROGRESS" = 0 ]; then
    ARGS=("--progress" "''${ARGS[@]}")
  fi
  if [ "$HAS_SUBMODULES" = 1 ]; then
    ARGS=("--jobs=$(nproc)" "''${ARGS[@]}")
  fi

  if fct_is_dry_run; then
    fct_dry_translated git clone "''${ARGS[@]}"
  fi

  fct_begin git-clone "$URL" "$(fct_abspath "$DEST")"

  set +e
  git clone "''${ARGS[@]}" 2>&1 | fct_cr_to_nl | fct_progress_git
  RC="''${PIPESTATUS[0]}"
  set -e

  if [ "$RC" -eq 0 ]; then
    fct_finish_ok
  else
    fct_finish_fail "Cloning $URL into $DEST failed; git exited $RC (see the messages above)."
  fi
  exit "$RC"
''
