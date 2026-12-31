# pm-script — the shell behind the `pm` command (./default.nix).
#
# Project folders (pm clone, pm new, pm branch) and short git commands that
# cascade into nested repos. default.nix declares the help screens and the
# projects root. Returns the script text.
{ ... }:

''
  _pm_help() { help_output; }

  _pm_attach() {
    local terminal="''${TERMINAL:-ghostty}"
    if [ -n "''${TMUX:-}" ]; then
      tmux switch-client -t "$1"
    elif [ -n "''${DISPLAY:-}''${WAYLAND_DISPLAY:-}" ] && command -v "$terminal" >/dev/null; then
      "$terminal" -e tmux attach-session -t "$1" >/dev/null 2>&1 &
      disown
    else
      exec tmux attach-session -t "$1"
    fi
  }

  # Color gating (the [ -t 1 ] check this used to do by hand) now lives
  # in printer-helper, so this is just a name lookup.
  _pm_color() {
    case "$1" in
      green) cell success "$2" ;;
      red) cell error "$2" ;;
      yellow) cell warning "$2" ;;
      *) printf '%s' "$2" ;;
    esac
    printf '\n'
  }

  _pm_subdirs() {
    for d in */; do
      d="''${d%/}"
      if [ -e "$d/.git" ]; then
        echo "$d"
      fi
    done
  }

  # Lists every top-level "branches*" folder of a project (branches,
  # branches-web, branches-mobile, ...), not just the literal
  # "branches" - a project can split its branch checkouts into
  # several such groups.
  _pm_branches_dirs() {
    local project_dir="$1"
    for d in "$project_dir"/branches*/; do
      [ -d "$d" ] && echo "''${d%/}"
    done
  }

  # Runs "$@" in $dir. In verbose mode, streams output classically. In
  # quiet mode (default), suppresses output and prints one colored
  # line instead - green on success, red (with the captured output
  # dumped afterward) on failure - so a real problem is still fully
  # visible.
  _pm_report() {
    # In quiet mode this wrapper also reports the nested pm invocation.
    # In verbose mode the child prints its own summary.
    if [[ $cmd == pm && ( $verbose == false || $3 == _pm_do_pm ) ]]; then
      local dir="$1" label="$2" before count unit=commits
      before="$(git -C "$dir" rev-parse --verify --quiet HEAD)" || before=""
      _pm_run "$@" || return $?
      # Count only the incoming history, excluding any new merge commit.
      # On an unborn branch the entire fetched history is new.
      if count="$(git -C "$dir" rev-list --count "''${before:+$before..}FETCH_HEAD" --)"; then
        if [[ $count == 1 ]]; then unit=commit; fi
        _pm_color green "$dir: $label success ($count $unit merged)"
      else
        _pm_color green "$dir: $label success (commit count unavailable)"
      fi
      return 0
    fi
    _pm_run "$@" || return $?
    if [ "$verbose" = false ]; then
      _pm_color green "$1: $2 success"
    fi
  }

  _pm_run() {
    local dir="$1" label="$2"
    shift 2
    if [ "$verbose" = true ]; then
      echo "-- $dir: $label --"
      ( cd "$dir" && "$@" )
      return $?
    fi
    # Backgrounded + waited on, not `$( ... )`: bash silently
    # absorbs Ctrl+C while synchronously waiting on a command
    # substitution, but `wait` on a background job is genuinely
    # interruptible, so this is what lets Ctrl+C actually cancel
    # a pm command instead of running to completion regardless.
    local out ec=0 outfile
    outfile="$(mktemp)"
    ( cd "$dir" && "$@" ) > "$outfile" 2>&1 &
    wait $! || ec=$?
    out="$(cat "$outfile")"
    rm -f "$outfile"
    if [ "$ec" -ne 0 ]; then
      _pm_color red "$dir: $label failed"
      printf '%s\n' "$out"
    fi
    return "$ec"
  }

  _pm_do_pr() { git fetch origin "$1" && git rebase FETCH_HEAD; }
  _pm_do_pm() { git fetch origin "$1" && git merge FETCH_HEAD; }
  _pm_do_fm() { git fetch upstream && git merge "upstream/$1"; }
  _pm_do_fr() { git fetch upstream && git rebase "upstream/$1"; }

  # A submodule is left on no branch by every checkout of its parent
  # (a pull or merge with submodule.recurse, git submodule update): a
  # commit made there belongs to no branch, and git push and git pull
  # then fail with "You are not currently on a branch". In a submodule
  # only, this puts it back on its remote's default branch (secrets:
  # main) at the commit it is on, when that only moves the branch
  # forward. When the branch has commits this one lacks, it stops and
  # says so instead. Anywhere else (not a submodule, or already on a
  # branch) it does nothing.
  _pm_attach_head() {
    git symbolic-ref -q HEAD > /dev/null && return 0
    [ -n "$(git rev-parse --show-superproject-working-tree 2>/dev/null)" ] || return 0
    local default
    default="$(git symbolic-ref -q refs/remotes/origin/HEAD | sed 's#.*/##')"
    if [ -z "$default" ]; then
      echo "pm: $(basename "$PWD") is on no branch, and its remote names no default branch to put it on" >&2
      return 1
    fi
    if git show-ref -q --verify "refs/heads/$default" && ! git merge-base --is-ancestor "$default" HEAD; then
      echo "pm: $(basename "$PWD") is on no branch, and its $default has commits this one lacks: check out $default and bring them together first" >&2
      return 1
    fi
    git checkout -q -B "$default" HEAD &&
      git branch -q --set-upstream-to="origin/$default" "$default"
  }

  _pm_do_p() { _pm_attach_head && git push; }
  _pm_do_pf() { _pm_attach_head && git push --force-with-lease; }
  _pm_do_pl() { _pm_attach_head && git pull; }

  # Runs before the current directory's own git action, so the deepest
  # nested repos commit/push/pull/etc first and parents run last.
  # Returns 1 if any subdir failed, so a merge/rebase-style caller can
  # skip its own (likely doomed) action instead of piling a second,
  # confusing conflict on top of the subdir's unresolved one. p/pl/pf
  # deliberately ignore this return value - a push/pull failure in one
  # subdir doesn't leave it in a state that would break an unrelated
  # push/pull at this level.
  _pm_cascade() {
    if [ "$no_sub" = true ]; then
      return 0
    fi
    local any_failed=false
    while IFS= read -r sub; do
      [ -z "$sub" ] && continue
      if ! _pm_report "$sub" "$*" "$0" "$@" "''${verbose_flag[@]}"; then
        any_failed=true
      fi
    done < <(_pm_subdirs)
    [ "$any_failed" = false ]
  }

  # Recursively commits depth-first (deepest nested repo first, this
  # directory last), reusing the exact same message everywhere. A
  # registered submodule (listed in this level's own .gitmodules) is
  # included in this level's `git add -A`, so committing inside it
  # also bumps the parent's gitlink pointer in the same run - no
  # separate "git add <submodule>" ever needed afterward. A stray
  # nested .git directory that ISN'T a registered submodule is instead
  # excluded, so it never gets swallowed as an ad-hoc embedded-repo
  # gitlink. This exclusion is unconditional; --no-sub only controls
  # whether we recurse into subdirs to commit their own changes.
  _pm_commit_recursive() {
    local dir="$1"
    local msgfile="$2"
    local subs=()
    local sub path
    local exclude=(Commit.md commit.md commit-changes.md)
    local pathspecs=(".")
    while IFS= read -r sub; do
      [ -z "$sub" ] && continue
      subs+=("$sub")
    done < <(cd "$dir" && _pm_subdirs)

    if [ "$no_sub" = false ]; then
      for sub in "''${subs[@]}"; do
        _pm_commit_recursive "$dir/$sub" "$msgfile" || echo "Warning: pm c failed in $dir/$sub" >&2
      done
    fi

    for sub in "''${subs[@]}"; do
      if ! ( cd "$dir" && git submodule status -- "$sub" >/dev/null 2>&1 ); then
        exclude+=("$sub")
      fi
    done

    # So a submodule's commit lands on its branch, not on no branch.
    ( cd "$dir" && _pm_attach_head ) || return 1

    # Git rejects an explicitly named ignored file even in an exclusion.
    # Let Git skip ignored paths itself and exclude only the remaining ones.
    for path in "''${exclude[@]}"; do
      [[ -e "$dir/$path" || -L "$dir/$path" ]] || continue
      if ! git -C "$dir" check-ignore --quiet -- "$path"; then
        pathspecs+=(":(exclude,literal)$path")
      fi
    done
    ( cd "$dir" && git add -A -- "''${pathspecs[@]}" ) || return 1

    if ( cd "$dir" && git diff --cached --quiet ); then
      echo "$dir: nothing to commit"
      return 0
    fi

    _pm_report "$dir" "commit" git commit -F "$msgfile"
  }

  # Aborts a lingering rebase or merge in the current directory, if any.
  _pm_abort_any() {
    local git_dir
    git_dir="$(git rev-parse --git-dir)"
    if [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ]; then
      git rebase --abort
    fi
    if [ -f "$git_dir/MERGE_HEAD" ]; then
      git merge --abort
    fi
  }

  # Same, recursively through every detected subdir - used to reset to
  # a clean slate after _pm_sync_recursive gives up on a branch, so a
  # caller that needs to keep going (pm get-all) can move on to the
  # next one instead of getting stuck on this one's leftover state.
  _pm_abort_any_recursive() {
    local dir="$1"
    local sub
    while IFS= read -r sub; do
      [ -z "$sub" ] && continue
      _pm_abort_any_recursive "$dir/$sub"
    done < <(cd "$dir" && _pm_subdirs)
    ( cd "$dir" && _pm_abort_any )
  }

  # Same as _pm_abort_any_recursive, but reports what it did instead of
  # doing it silently - used by `pm ab`, the manual escape hatch.
  _pm_abort_report_recursive() {
    local dir="$1"
    local sub
    if [ "$no_sub" = false ]; then
      while IFS= read -r sub; do
        [ -z "$sub" ] && continue
        _pm_abort_report_recursive "$dir/$sub"
      done < <(cd "$dir" && _pm_subdirs)
    fi
    (
      cd "$dir" || exit 1
      git_dir="$(git rev-parse --git-dir)"
      if [ -d "$git_dir/rebase-merge" ] || [ -d "$git_dir/rebase-apply" ]; then
        git rebase --abort
        _pm_color green "$dir: aborted rebase"
      elif [ -f "$git_dir/MERGE_HEAD" ]; then
        git merge --abort
        _pm_color green "$dir: aborted merge"
      else
        echo "$dir: nothing to abort"
      fi
    )
  }

  # Tries to bring $dir up to date with <branch> via rebase first (for
  # cleaner history); if that conflicts, aborts it and tries a merge
  # instead. Only returns failure - leaving whatever conflicted state
  # in place for the user to resolve - if BOTH attempts conflict.
  # Recurses depth-first through subdir repos with the same fallback at
  # every level, stopping immediately (not trying sibling subdirs) the
  # first time a level can't be synced either way, since the parent's
  # own attempt would almost certainly fail too (e.g. on the submodule
  # pointer) and just add a second, more confusing conflict on top.
  #
  # A registered submodule doesn't share the parent project's branch
  # names (e.g. "secrets" has no "app-configs-97" branch - it's one
  # shared repo across every project branch), so it's synced against
  # its own remote default branch instead of $branch. A plain nested
  # repo (not a submodule) is assumed to mirror the parent's branch
  # names and keeps using $branch as-is.
  _pm_sync_recursive() {
    local dir="$1"
    local branch="$2"
    local subs=()
    local sub
    while IFS= read -r sub; do
      [ -z "$sub" ] && continue
      subs+=("$sub")
    done < <(cd "$dir" && _pm_subdirs)

    if [ "$no_sub" = false ]; then
      for sub in "''${subs[@]}"; do
        local sub_branch="$branch"
        if ( cd "$dir" && git submodule status -- "$sub" >/dev/null 2>&1 ); then
          local sub_default
          sub_default="$(cd "$dir/$sub" && git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's#.*/##')"
          if [ -n "$sub_default" ]; then
            sub_branch="$sub_default"
          fi
        fi
        if ! _pm_sync_recursive "$dir/$sub" "$sub_branch"; then
          echo "Error: could not sync $dir/$sub via rebase or merge - resolve it there, then rerun" >&2
          return 1
        fi
      done
    fi

    if [ "$verbose" = true ]; then
      echo "-- $dir: sync onto $branch --"
      if ( cd "$dir" && git fetch origin "$branch" && git rebase FETCH_HEAD ); then
        return 0
      fi
      ( cd "$dir" && _pm_abort_any )
      echo "pm: rebase onto $branch failed in $dir, trying a merge instead"
      if ( cd "$dir" && git fetch origin "$branch" && git merge FETCH_HEAD ); then
        return 0
      fi
      echo "pm: merge also conflicted in $dir - resolve manually (git status), then rerun" >&2
      return 1
    fi

    # Backgrounded + waited on, not `$( ... )` - see _pm_report for
    # why: only this way does Ctrl+C actually interrupt it.
    local out ec=0 outfile
    outfile="$(mktemp)"
    ( cd "$dir" && git fetch origin "$branch" && git rebase FETCH_HEAD ) > "$outfile" 2>&1 &
    wait $! || ec=$?
    out="$(cat "$outfile")"
    rm -f "$outfile"
    if [ "$ec" -eq 0 ]; then
      _pm_color green "$dir: rebase success"
      return 0
    fi

    _pm_color yellow "$dir: rebase fail, trying merge"
    ( cd "$dir" && _pm_abort_any )

    local ec2=0
    outfile="$(mktemp)"
    ( cd "$dir" && git fetch origin "$branch" && git merge FETCH_HEAD ) > "$outfile" 2>&1 &
    wait $! || ec2=$?
    out="$(cat "$outfile")"
    rm -f "$outfile"
    if [ "$ec2" -eq 0 ]; then
      _pm_color green "$dir: merge success"
      return 0
    fi

    _pm_color red "$dir: merge fail - resolve conflicts, exiting"
    printf '%s\n' "$out"
    return 1
  }

  # Strip --no-sub and --verbose from anywhere in argv
  no_sub=false
  verbose=false
  _pm_args=()
  for arg in "$@"; do
    case "$arg" in
      --no-sub) no_sub=true ;;
      --verbose) verbose=true ;;
      *) _pm_args+=("$arg") ;;
    esac
  done
  set -- "''${_pm_args[@]}"

  no_sub_flag=()
  if [ "$no_sub" = true ]; then
    no_sub_flag=(--no-sub)
  fi
  verbose_flag=()
  if [ "$verbose" = true ]; then
    verbose_flag=(--verbose)
  fi

  # -h anywhere asks for the screen of the deepest command before it: `pm
  # clone -h`, `pm c -h`. Only an argument that is exactly -h or --help
  # counts, so `pm c "fix -h parsing"` still commits. A project's name is not a
  # word the help knows, so a fan-out (`pm Matrix p -h`) gets the fan-out's
  # own line.
  if help_wanted "$@"; then
    if [ "''${1:-}" = create ]; then
      shift
      set -- clone "$@"
    fi
    if [ $# -ge 1 ] && [ -n "$(_pm_branches_dirs "$PERSEPHONE_PROJECTS_ROOT/$1")" ]; then
      help_output '<name>'
    else
      help_output "$@"
    fi
    exit 0
  fi

  if [ $# -eq 0 ]; then
    _pm_help
    exit 0
  fi

  # Project-wide fan-out: pm <project-name> <p|pl|pf|pr|pm|fm|fr> [<branch>]
  if [ $# -ge 2 ] && [ -n "$(_pm_branches_dirs "$PERSEPHONE_PROJECTS_ROOT/$1")" ]; then
    case "$2" in
      p|pl|pf|pr|pm|fm|fr)
        fan_project="$1"
        fan_cmd="$2"
        shift 2
        while IFS= read -r fan_branches_dir; do
          [ -z "$fan_branches_dir" ] && continue
          for fan_dir in "$fan_branches_dir"/*/; do
            fan_dir="''${fan_dir%/}"
            if [ -e "$fan_dir/.git" ]; then
              echo "== $(basename "$fan_branches_dir")/$(basename "$fan_dir") =="
              ( cd "$fan_dir" && "$0" "$fan_cmd" "$@" "''${no_sub_flag[@]}" "''${verbose_flag[@]}" ) || echo "Warning: pm $fan_cmd failed in $fan_dir" >&2
            fi
          done
        done < <(_pm_branches_dirs "$PERSEPHONE_PROJECTS_ROOT/$fan_project")
        exit 0
        ;;
    esac
  fi

  cmd="$1"
  shift

  case "$cmd" in
    shell)
      if [ "$PM_IN_SANDBOX" = 1 ]; then
        case "''${1:-}" in
          list) exec tmux list-sessions ;;
          ""|open) echo "Already in the project shell."; exit 0 ;;
          *) echo "Manage project shells, packages and machines from the host." >&2; exit 1 ;;
        esac
      fi
      # Only automatic branch panes select the Matrix development shell.
      # Ordinary pm shell commands (including config) keep their project scope.
      if [[ ''${1:-} == --branch ]]; then
        shift
        if [[ $# != 1 || ( $1 != claude && $1 != resume ) ]]; then
          echo "Usage: pm shell --branch claude|resume" >&2
          exit 1
        fi
        if [[ -n $PM_CONFIG_SHELL && $PWD == "$PERSEPHONE_PROJECTS_ROOT/Matrix/branches/"* ]]; then
          if [[ $1 == resume ]]; then
            # Check for previous sessions in the sandbox's own Claude home.
            # shellcheck disable=SC2016
            exec "$PM_CONFIG_SHELL" config --path "$PWD" bash -c '
              if compgen -G "$HOME/.claude/projects/*/*.jsonl" >/dev/null; then
                exec claude --continue
              fi
              exec claude
            '
          fi
          exec "$PM_CONFIG_SHELL" config --path "$PWD" claude
        fi
      fi
      if ! command -v matrix-project-shell >/dev/null; then
        echo "Run pm shell inside a project on a host with OpenShell enabled." >&2
        exit 1
      fi
      exec matrix-project-shell "$@"
      ;;

    help|-h|--help)
      help_output "$@"
      ;;

    # `create` is what this was called before; kept so muscle memory and old
    # scripts keep working.
    clone|create)
      depth=""
      create_args=()
      while [ $# -gt 0 ]; do
        case "$1" in
          --depth)
            depth="''${2:-}"
            shift 2
            ;;
          --depth=*)
            depth="''${1#--depth=}"
            shift
            ;;
          *)
            create_args+=("$1")
            shift
            ;;
        esac
      done
      set -- "''${create_args[@]}"

      if [ $# -ne 1 ]; then
        echo "Usage: pm clone [--depth <n>] <git-url|project-name>" >&2
        exit 1
      fi

      if [ -n "$depth" ] && ! [[ "$depth" =~ ^[0-9]+$ ]]; then
        echo "Error: --depth must be a positive integer" >&2
        exit 1
      fi

      input="$1"
      is_git_url=false
      if [[ "$input" == *"://"* || "$input" == git@*:* ]]; then
        is_git_url=true
      fi

      if [ "$is_git_url" = true ]; then
        raw_name="$(basename "$input")"
        raw_name="''${raw_name%.git}"
      else
        raw_name="$input"
      fi

      if [[ "$raw_name" == *-* || "$raw_name" == *_* ]]; then
        project_name=""
        IFS='-_' read -ra name_parts <<< "$raw_name"
        for part in "''${name_parts[@]}"; do
          project_name+="''${part^}"
        done
      else
        project_name="''${raw_name^}"
      fi

      project_dir="$PERSEPHONE_PROJECTS_ROOT/$project_name"

      # Check every error condition up front, before touching anything
      if [ -e "$project_dir" ]; then
        echo "Error: project folder already exists: $project_dir" >&2
        exit 1
      fi

      session_name="''${project_name//[.:]/_}"
      if tmux has-session -t "=$session_name" 2>/dev/null; then
        echo "Error: tmux session already exists: $project_name" >&2
        exit 1
      fi

      mkdir -p "$project_dir"/{branches,assets,secrets,builds,tools,referanced-repos,scripts,tests}
      if [ "$is_git_url" = true ]; then
        if [ -n "$depth" ]; then
          git clone --depth "$depth" "$input" "$project_dir/branches/main"
        else
          git clone "$input" "$project_dir/branches/main"
        fi
        repo_json="\"$input\""
      else
        git init "$project_dir/branches/main" >/dev/null
        repo_json="null"
      fi

      created_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      cat > "$project_dir/project.json" <<PMJSON
  {
    "schema": "pm.project/v1",
    "name": "$project_name",
    "path": "$project_dir",
    "repo_url": $repo_json,
    "created_at": "$created_at",
    "created_on_host": "$HOSTNAME",
    "description": ""
  }
  PMJSON

      main_dir="$project_dir/branches/main"
      session="$(tmux new-session -d -P -F '#{session_id}' -s "$session_name" -n "EDITOR" -c "$main_dir" "nvim .")"
      if [ "$PM_PROJECT_SHELL" = 1 ]; then
        # The new pane expands SHELL.
        # shellcheck disable=SC2016
        window="$(tmux new-window -P -F '#{window_id}' -t "$session" -n main -c "$main_dir" 'pm shell --branch claude || exec "$SHELL"')"
        tmux split-window -dh -t "$window" -c "$main_dir"
      else
        tmux new-window -t "$session" -n main -c "$main_dir"
      fi
      _pm_attach "$session"
      ;;

    new)
      if [ "''${1:-}" = branch ] && [ $# -eq 2 ]; then
        shift
        if [ -n "''${TMUX:-}" ]; then
          exec tmux new-window -c "$PWD" pm branch "$1"
        fi
        exec "$0" branch "$1"
      fi
      if [ $# -ne 1 ]; then
        echo "Usage: pm new <project-name>" >&2
        exit 1
      fi

      repo_name="$1"
      gh repo create "$repo_name" --private >/dev/null
      clone_url="$(gh repo view "$repo_name" --json url -q .url)"
      exec "$0" clone "$clone_url"
      ;;

    branch)
      if [ $# -ne 1 ]; then
        echo "Usage: pm branch <branch-name>" >&2
        exit 1
      fi

      if [ -z "''${TMUX:-}" ]; then
        relative="''${PWD#"$PERSEPHONE_PROJECTS_ROOT"/}"
        project_name="''${relative%%/*}"
        if [ "$relative" = "$PWD" ] || [ -z "$project_name" ]; then
          echo "Run pm branch from a project folder or its tmux session." >&2
          exit 1
        fi
        session_name="''${project_name//[.:]/_}"
        if ! tmux has-session -t "=$session_name" 2>/dev/null; then
          tmux new-session -d -s "$session_name" -n EDITOR -c "$PWD" "nvim ."
        fi
        tmux new-window -t "=$session_name:" -c "$PWD" pm branch "$1"
        _pm_attach "=$session_name"
        exit 0
      fi

      project_name="$(tmux display-message -p '#S')"
      # tmux replaces dots in session names. Prefer the actual folder.
      if [[ "$PWD" == "$PERSEPHONE_PROJECTS_ROOT/"* ]]; then
        relative="''${PWD#"$PERSEPHONE_PROJECTS_ROOT"/}"
        project_name="''${relative%%/*}"
      fi
      branch_title="$1"
      if [[ -z "$branch_title" || "$branch_title" == [.-]* || "$branch_title" == */* ]]; then
        echo "Use a single branch folder name." >&2
        exit 1
      fi

      project_dir="$PERSEPHONE_PROJECTS_ROOT/$project_name"

      if [ ! -d "$project_dir" ]; then
        echo "Error: project folder not found: $project_dir (tmux session name must match the project folder name)" >&2
        exit 1
      fi

      branches_dirs=()
      while IFS= read -r bd; do
        [ -n "$bd" ] && branches_dirs+=("$bd")
      done < <(_pm_branches_dirs "$project_dir")

      if [ "''${#branches_dirs[@]}" -eq 0 ]; then
        echo "Error: no branches* folder found under $project_dir" >&2
        exit 1
      fi

      # Creates the branch in every branches* group (branches,
      # branches-web, branches-mobile, ...), not just one. From here
      # on, a failure in one group (network hiccup on push, a stale
      # remote branch of the same name, no main folder there, ...)
      # must not take the window down with it, and must not stop the
      # other groups from being created. Without this, the window's
      # only process dies under the global `set -euo pipefail` and
      # tmux closes the window outright - which looked like
      # "creating a branch sometimes just doesn't open a window",
      # with no visible error, since the window vanished along with
      # it.
      set +e
      primary_dir=""
      landed_dir=""
      created_dirs=()
      for bd in "''${branches_dirs[@]}"; do
        main_dir="$bd/main"
        target_dir="$bd/$branch_title"

        if [ ! -d "$main_dir" ]; then
          echo "Warning: no main folder in $bd, skipping" >&2
          continue
        fi
        if [ -e "$target_dir" ]; then
          echo "Warning: $target_dir already exists, skipping" >&2
          continue
        fi

        cp -a "$main_dir" "$target_dir" || continue
        git -C "$target_dir" checkout -b "$branch_title" || continue
        git -C "$target_dir" push -u origin "$branch_title"

        created_dirs+=("$target_dir")
        [ -z "$landed_dir" ] && landed_dir="$target_dir"
        [ "$(basename "$bd")" = "branches" ] && primary_dir="$target_dir"
      done
      set -e

      tmux rename-window "$branch_title" 2>/dev/null || true

      target_dir="''${primary_dir:-$landed_dir}"
      if [ "$PM_PROJECT_SHELL" = 1 ]; then
        for extra in "''${created_dirs[@]}"; do
          [ "$extra" != "$target_dir" ] || continue
          group="$(basename "$(dirname "$extra")")"
          # shellcheck disable=SC2016
          window="$(tmux new-window -dP -F '#{window_id}' -n "$group-$branch_title" -c "$extra" 'pm shell --branch claude || exec "$SHELL"')"
          tmux split-window -dh -t "$window" -c "$extra"
        done
      fi
      if [ -n "$target_dir" ] && cd "$target_dir" 2>/dev/null; then
        final_dir="$target_dir"
      else
        cd "$project_dir"
        final_dir="$project_dir"
      fi

      # Keep a host pane for pmc. Never fall back to a host agent if
      # OpenShell is unavailable or the checkout was not created.
      tmux split-window -dh -c "$final_dir" 2>/dev/null || true
      if [ "$PM_PROJECT_SHELL" = 1 ]; then
        if [ -n "$target_dir" ] && [ "$final_dir" = "$target_dir" ]; then
          "$0" shell --branch claude || exec "$SHELL"
          exit 0
        fi
        echo "No new checkout to open." >&2
        exec "$SHELL"
      fi
      exec claude
      ;;

    c)
      # Older callers used 0 when there was no issue. Keep the draft's
      # actual titles, including any numbered entries alongside those.
      if [[ "''${1:-}" =~ ^#?0$ && ( $# == 1 || "''${2:-}" == --dry-run ) ]]; then
        shift
      fi
      case "''${1:-}" in
        ""|--*)
          exec python3 -I "$PM_COMMIT_HELPER" "''${verbose_flag[@]}" "$@"
          ;;
      esac

      tmp_msg="$(mktemp)"
      trap 'rm -f "$tmp_msg"' EXIT

      # Older agents still write a single #{id} draft. Never interpret an old
      # issue-number command as a literal message that commits every file.
      if [[ "$*" =~ ^#?[0-9]+([[:space:]]+#?[0-9]+)*$ ]]; then
        if [[ $# != 1 || -f Commit.md || -f commit.md || ! -f commit-changes.md ]] ||
           ! grep -qF '#{id}' commit-changes.md; then
          echo "Put each issue number in Commit.md and run pm c without a number." >&2
          exit 1
        fi
        issue="''${1#\#}"
        content="$(cat commit-changes.md)"
        printf '%s\n' "''${content//\{id\}/$issue}" > "$tmp_msg"
        head_before="$(git rev-parse HEAD 2>/dev/null || echo none)"
        _pm_commit_recursive "." "$tmp_msg"
        if [[ "$head_before" != "$(git rev-parse HEAD 2>/dev/null || echo none)" ]]; then
          rm -f commit-changes.md
        fi
      else
        printf '%s\n' "$*" > "$tmp_msg"
        _pm_commit_recursive "." "$tmp_msg"
      fi
      ;;

    l)
      git log --graph --date=relative --pretty=format:'%C(auto)%h%d %s %C(dim white)(%ad)%C(reset)'
      ;;

    d)
      if [ $# -eq 0 ]; then
        git diff
      elif [ $# -eq 1 ]; then
        git diff "$1"
      else
        git diff "$1" "$2"
      fi
      ;;

    pl)
      _pm_cascade pl || true
      if [ $# -eq 0 ]; then
        _pm_report "." "pull" _pm_do_pl
      else
        _pm_report "." "pull" git pull origin "$1"
      fi
      ;;

    p)
      _pm_cascade p || true
      if [ $# -eq 0 ]; then
        _pm_report "." "push" _pm_do_p
      else
        _pm_report "." "push" git push origin "HEAD:$1"
      fi
      ;;

    pf)
      _pm_cascade pf || true
      if [ $# -eq 0 ]; then
        _pm_report "." "push force" _pm_do_pf
      else
        _pm_report "." "push force" git push --force-with-lease origin "HEAD:$1"
      fi
      ;;

    pr)
      if ! _pm_cascade pr; then
        echo "Error: pm pr failed in a subdirectory - resolve the conflict there, then rerun" >&2
        exit 1
      fi
      branch="''${1:-$(git branch --show-current)}"
      _pm_report "." "rebase onto $branch" _pm_do_pr "$branch"
      ;;

    pm)
      if ! _pm_cascade pm; then
        echo "Error: pm pm failed in a subdirectory - resolve the conflict there, then rerun" >&2
        exit 1
      fi
      branch="''${1:-$(git branch --show-current)}"
      _pm_report "." "merge $branch" _pm_do_pm "$branch"
      ;;

    fm)
      if ! git remote get-url upstream >/dev/null 2>&1; then
        echo "Error: no 'upstream' remote configured (git remote add upstream <url>)" >&2
        exit 1
      fi
      if ! _pm_cascade fm; then
        echo "Error: pm fm failed in a subdirectory - resolve the conflict there, then rerun" >&2
        exit 1
      fi
      branch="''${1:-$(git branch --show-current)}"
      _pm_report "." "merge upstream/$branch" _pm_do_fm "$branch"
      ;;

    fr)
      if ! git remote get-url upstream >/dev/null 2>&1; then
        echo "Error: no 'upstream' remote configured (git remote add upstream <url>)" >&2
        exit 1
      fi
      if ! _pm_cascade fr; then
        echo "Error: pm fr failed in a subdirectory - resolve the conflict there, then rerun" >&2
        exit 1
      fi
      branch="''${1:-$(git branch --show-current)}"
      _pm_report "." "rebase onto upstream/$branch" _pm_do_fr "$branch"
      ;;

    undo)
      git reset --soft HEAD~1
      ;;

    ab)
      _pm_abort_report_recursive "."
      ;;

    stash)
      git stash -u
      ;;

    unstash)
      git stash pop
      ;;

    b)
      branch="''${1:-}"
      if [ -z "$branch" ]; then
        echo "Usage: pm b <branch>" >&2
        exit 1
      fi
      git checkout -b "$branch"
      ;;

    bd)
      branch="''${1:-}"
      if [ -z "$branch" ]; then
        echo "Usage: pm bd <branch>" >&2
        exit 1
      fi
      git branch -d "$branch"
      ;;

    brd)
      branch="''${1:-}"
      if [ -z "$branch" ]; then
        echo "Usage: pm brd <branch>" >&2
        exit 1
      fi
      git push origin --delete "$branch"
      ;;

    bren)
      if [ $# -eq 1 ]; then
        old="$(git branch --show-current)"
        new="$1"
      elif [ $# -eq 2 ]; then
        old="$1"
        new="$2"
      else
        echo "Usage: pm bren [<old>] <new>" >&2
        exit 1
      fi
      had_upstream=0
      git rev-parse --abbrev-ref --symbolic-full-name "$old@{upstream}" >/dev/null 2>&1 && had_upstream=1
      git branch -m "$old" "$new"
      if [ "$had_upstream" -eq 1 ]; then
        git push origin "$new" && git push origin --delete "$old"
        git branch --set-upstream-to="origin/$new" "$new"
      fi
      ;;

    brren)
      if [ $# -eq 1 ]; then
        old="$(git branch --show-current)"
        new="$1"
      elif [ $# -eq 2 ]; then
        old="$1"
        new="$2"
      else
        echo "Usage: pm brren [<old>] <new>" >&2
        exit 1
      fi
      git fetch origin >/dev/null 2>&1
      if ! git show-ref --verify --quiet "refs/remotes/origin/$old"; then
        echo "origin/$old not found" >&2
        exit 1
      fi
      git push origin "origin/$old:refs/heads/$new" && git push origin --delete "$old"
      if [ "$(git branch --show-current)" = "$new" ]; then
        git branch --set-upstream-to="origin/$new" "$new"
      fi
      ;;

    sent)
      if [ $# -lt 1 ] || [[ "$1" == --dry-run || "$1" == --hunks ]]; then
        echo 'Usage: pm sent ["message"] <branch>' >&2
        exit 1
      fi
      branch_x="''${*: -1}"
      commit_args=("''${@:1:$#-1}")
      echo "commits:"
      "$0" c "''${commit_args[@]}" "''${no_sub_flag[@]}" "''${verbose_flag[@]}" || exit 1
      echo "pulls:"
      _pm_sync_recursive "." "$branch_x" || exit 1
      echo "pushes:"
      # pf, not p: a rebase (tried before the merge fallback) rewrites
      # this branch's commits, so the push must be forced - a plain
      # push can never fast-forward after that.
      "$0" pf "''${no_sub_flag[@]}" "''${verbose_flag[@]}"
      ;;

    get)
      if [ $# -ne 1 ]; then
        echo "Usage: pm get <branch-x>" >&2
        exit 1
      fi
      echo "pulls:"
      "$0" pl "''${no_sub_flag[@]}" "''${verbose_flag[@]}" || exit 1
      _pm_sync_recursive "." "$1" || exit 1
      echo "pushes:"
      "$0" pf "''${no_sub_flag[@]}" "''${verbose_flag[@]}"
      ;;

    get-all)
      echo "pulls:"
      "$0" pl "''${no_sub_flag[@]}" "''${verbose_flag[@]}"
      current_branch="$(git branch --show-current)"
      results=()
      while IFS= read -r rb; do
        [ -z "$rb" ] && continue
        [ "$rb" = "$current_branch" ] && continue
        if _pm_sync_recursive "." "$rb" && "$0" pf "''${no_sub_flag[@]}" "''${verbose_flag[@]}"; then
          results+=("$(_pm_color green "$rb -> success")")
        else
          _pm_abort_any_recursive "."
          results+=("$(_pm_color red "$rb -> needs merge")")
        fi
      done < <(git ls-remote --heads origin | awk '{print $2}' | sed 's#refs/heads/##')

      echo
      echo "== pm get-all summary =="
      for r in "''${results[@]}"; do
        echo "$r"
      done
      ;;

    *)
      echo "Unknown pm command: $cmd" >&2
      _pm_help
      exit 1
      ;;
  esac
''
