# git-sync — keeps a list of git repositories cloned and pulled.
#
# How it works:
#   1. One user service and timer per repository.
#   2. A missing repository is cloned on its first run; after that each run
#      pulls. autoCommit and autoPush can commit and push local changes too.
#   3. A checkout on a tag or commit (not a branch) is left alone, with a
#      warning. Every run writes a record to logPath.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/git-sync ];
# Settings:    repos, in the host file's home-manager.users.<user>
{ config, pkgs, lib, hostName, ... }:
let
  cfg = config.services.git-sync;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
  pause = import ../../helpers/sync-pause-helper.nix { };
  dataSaverCheck = (import ../../helpers/mobile-data-helper.nix { inherit lib; }).dataSaverCheck hostName;

  mkRunner = repo:
    printer.mkApp {
      name = "git-sync-${repo.name}";
      description = "Clone/pull/commit/push ${repo.path} against ${repo.url}.";
      usage = "git-sync-${repo.name}   (run by git-sync-${repo.name}.timer)";
      # gawk: the disk check pipes df into awk, which PATH only had by luck.
      runtimeInputs = with pkgs; [ git openssh coreutils gawk ] ++ lib.optional (dataSaverCheck != "") networkmanager;
      preamble = ''
        MATRIX_LOG_HOST="${hostName}"
        MATRIX_LOG_FILE="${cfg.logPath}"
      '';
      text = ''
        # Started by its unit, with no arguments. Asked for help, it says what
        # it is instead of running.
        if help_wanted "$@"; then help_output; exit 0; fi

        log() {
          local st="$1"; shift
          case "$st" in success | warn | fail) OUTCOME_LOGGED=1 ;; esac
          log_output --journal --tag matrix-git-sync --service git-sync --command sync --status "$st" --name "${repo.name}" --log "$*"
        }

        # log_output swallows a failed write to the log file, so a file this
        # user cannot write made every run look silent. Say so on stderr,
        # which the journal keeps.
        LOG_DIR="$(dirname "$MATRIX_LOG_FILE")"
        mkdir -p "$LOG_DIR" 2>/dev/null || true
        if { [ -e "$MATRIX_LOG_FILE" ] && [ ! -w "$MATRIX_LOG_FILE" ]; } \
          || { [ ! -e "$MATRIX_LOG_FILE" ] && [ ! -w "$LOG_DIR" ]; }; then
          printf '%s\n' "git-sync: cannot write the log file $MATRIX_LOG_FILE; this run's events reach the journal only" >&2
        fi

        # One last record for any exit nothing below explained (a git command
        # failing under `set -e` outside the guarded calls). Every expected
        # outcome logs its own record, so this only speaks when nothing did.
        OUTCOME_LOGGED=0
        log_unexplained_exit() {
          local rc="$1"
          if [ "$rc" -ne 0 ] && [ "$OUTCOME_LOGGED" -eq 0 ]; then
            log fail "stopped with exit status $rc before logging a result; the error is in the journal (journalctl --user -t matrix-git-sync)"
          fi
        }
        trap 'EXIT_RC=$?; log_unexplained_exit "$EXIT_RC"; restore_submodules' EXIT

        # What a failed git command said, in a line: its last three lines, and
        # for the messages that hide what happened, what they mean. "Could not
        # read from remote repository … correct access rights" is what ssh
        # prints for a network that is down as much as for a key GitHub
        # refused; the next run tries again either way.
        git_said() {
          local out="$1" said
          said="$(printf '%s' "$out" | tail -3 | tr '\n' ' ')"
          case "$out" in
            *'Could not read from remote repository'*)
              said="could not reach ${repo.url} (the network was down, or the SSH key was refused); the next run tries again — git said: $said" ;;
          esac
          printf '%s' "$said"
        }

        # Git only stashes the top-level changes on pull. Keep any changes in
        # registered submodules safe too. If a change conflicts, keep its stash.
        stash_submodules() {
          local sub out
          [ -f .gitmodules ] || return 0
          # shellcheck disable=SC2016 # $displaypath is set by git, inside foreach
          while IFS= read -r sub; do
            [ -n "$sub" ] && [ -n "$(git -C "$sub" status --porcelain 2>/dev/null)" ] || continue
            if out="$(git -C "$sub" stash push --include-untracked -m "git-sync autostash" 2>&1)"; then
              STASHED_SUBMODULES+=("$sub")
            else
              log fail "could not set aside the local changes in the submodule $sub before pulling: $(git_said "$out")"
              exit 1
            fi
          done < <(git submodule foreach --quiet --recursive 'printf "%s\n" "$displaypath"' 2>/dev/null)
        }
        restore_submodules() {
          local sub out
          for sub in "''${STASHED_SUBMODULES[@]}"; do
            if ! out="$(git -C "$sub" stash pop 2>&1)"; then
              # A clash leaves conflict markers in the files (a broken
              # secrets JSON stops every rebuild) and keeps the stash. The
              # half-applied result goes; the changes stay whole in the stash.
              git -C "$sub" reset -q --hard 2>/dev/null || true
              log warn "the local changes in the submodule $sub clash with what was pulled, so they were not put back; they are kept whole in its stash: see git -C ${repo.path}/$sub stash show -p, and git -C ${repo.path}/$sub stash pop to put them back by hand"
            fi
          done
          STASHED_SUBMODULES=()
        }

        # Paused by `matrix sync pause` (sync-pause-helper.nix): nothing until
        # `matrix sync resume`.
        if ${pause.check}; then
          log warn "skipped: syncing is paused on ${hostName} (matrix sync resume starts it again)"
          exit 0
        fi
        ${dataSaverCheck}

        ${lib.optionalString (repo.minFreeSpaceMB > 0) ''
        # Disk space floor, checked against the nearest existing ancestor of
        # `path` so it works before the repo is cloned as well as after. A
        # df failure isn't a reason to block — only a clear below-the-floor
        # reading is, and unlike a missed pull or push this is a real
        # failure, not a routine skip.
        DISK_CHECK_PATH="${repo.path}"
        while [ -n "$DISK_CHECK_PATH" ] && [ "$DISK_CHECK_PATH" != "/" ] && [ ! -d "$DISK_CHECK_PATH" ]; do
          DISK_CHECK_PATH="$(dirname "$DISK_CHECK_PATH")"
        done
        if [ -d "$DISK_CHECK_PATH" ]; then
          DISK_FREE_MB="$(df -Pm "$DISK_CHECK_PATH" 2>/dev/null | awk 'NR==2{print $4}')"
          if [ -n "$DISK_FREE_MB" ] && [ "$DISK_FREE_MB" -lt ${toString repo.minFreeSpaceMB} ] 2>/dev/null; then
            log fail "only ''${DISK_FREE_MB}MB free near $DISK_CHECK_PATH, below the required ${toString repo.minFreeSpaceMB}MB"
            exit 1
          fi
        fi
        ''}

        # Not yet cloned: this is the only thing a fresh repo needs before
        # every later run finds a real working tree at `path`. mkdir -p on
        # the parent because git clone will not create missing parents
        # itself, only the leaf directory.
        if [ ! -d "${repo.path}/.git" ]; then
          log started "cloning ${repo.url} into ${repo.path}"
          if ! MKDIR_OUT="$(mkdir -p "$(dirname "${repo.path}")" 2>&1)"; then
            log fail "could not create the parent folder of ${repo.path}: $MKDIR_OUT"
            exit 1
          fi
          if CLONE_OUT="$(git clone --recurse-submodules ${lib.optionalString (repo.branch != "") "--branch ${lib.escapeShellArg repo.branch} "}${lib.escapeShellArg repo.url} ${lib.escapeShellArg repo.path} 2>&1)"; then
            log success "cloned"
          else
            log fail "$(printf '%s' "$CLONE_OUT" | tail -3 | tr '\n' ' ')"
            exit 1
          fi
          exit 0
        fi

        if ! cd "${repo.path}"; then
          log fail "could not enter ${repo.path}"
          exit 1
        fi

        # matrix build and matrix update hold this lock while they use
        # the checkout. A later timer run will pick up any new commits.
        exec 8<.git
        if ! flock -n 8; then
          log warn "skipped because another job is using ${repo.path}"
          exit 0
        fi

        # A detached HEAD — a checkout pinned to a tag or a commit, like a
        # Flutter SDK held at a release — has no branch to pull into, commit
        # onto or push. `git pull` failed on it every run and the unit never
        # left the failed state. The pin is deliberate, so say so and stop.
        # A rebase in progress detaches HEAD too; that one is left alone
        # until whoever started it finishes.
        if ! git symbolic-ref -q HEAD >/dev/null; then
          if [ -d "$(git rev-parse --git-path rebase-merge)" ] || [ -d "$(git rev-parse --git-path rebase-apply)" ]; then
            log warn "a rebase is in progress here — not syncing until it is finished"
          elif TAG="$(git describe --tags --exact-match 2>/dev/null)"; then
            log warn "on tag $TAG, not a branch — not pulling"
          else
            log warn "on commit $(git rev-parse --short HEAD 2>/dev/null || echo unknown), not a branch — not pulling"
          fi
          exit 0
        fi

        ${lib.optionalString (repo.fastForwardOnly && repo.branch != "") ''
        if [ "$(git branch --show-current)" != ${lib.escapeShellArg repo.branch} ]; then
          log warn "skipped: the configured branch is not checked out"
          exit 0
        fi
        ''}

        # Committed before pulling, not after: pulling into a dirty tree is
        # what turns an ordinary fast-forward into a conflict, so whatever
        # this repo has sitting uncommitted is folded in first, and the pull
        # below only ever has to merge commits with commits.
        ${lib.optionalString repo.autoCommit ''
        if [ -n "$(git status --porcelain)" ]; then
          # Guarded: a bare `git add` that failed (a stale index.lock) ended
          # the run under `set -e` with nothing logged, and a failed commit
          # was dropped without a word.
          if ! ADD_OUT="$(git add -A 2>&1)"; then
            log fail "could not stage local changes: $(printf '%s' "$ADD_OUT" | tail -3 | tr '\n' ' ')"
            exit 1
          fi
          if COMMIT_OUT="$(git commit -m ${lib.escapeShellArg repo.commitMessage} 2>&1)"; then
            log started "committed local changes"
          else
            log warn "could not commit local changes: $(printf '%s' "$COMMIT_OUT" | tail -3 | tr '\n' ' ')"
          fi
        fi
        ''}

        ${lib.optionalString (repo.autoPull && repo.fastForwardOnly) ''
        # A managed checkout can still have the previous repository as its
        # upstream. Never rebase its local history onto the new repository.
        if ! PULL_OUT="$(git -c submodule.recurse=false pull --ff-only ${lib.optionalString (repo.branch != "") (lib.escapeShellArgs [ repo.url repo.branch ])} 2>&1)"; then
          log fail "pull failed: $(git_said "$PULL_OUT")"
          exit 1
        fi
        ''}

        ${lib.optionalString (repo.autoPull && !repo.fastForwardOnly) ''
        # --autostash covers whatever autoCommit above didn't (untracked
        # files it added but a commit that then failed, or autoCommit simply
        # being off) — same reasoning, just as rebase's own safety net rather
        # than a separate step. A conflicting rebase is aborted rather than
        # left half-done, so the next run starts from a clean tree instead of
        # failing forever on a conflict nobody resolved.
        stash_submodules
        if ! PULL_OUT="$(git pull --rebase --autostash 2>&1)"; then
          git rebase --abort 2>/dev/null || true
          log fail "pull failed: $(git_said "$PULL_OUT")"
          exit 1
        fi

        # Follow any registered submodules after updating the parent repository.
        if [ -f .gitmodules ]; then
          if ! SUBMODULE_OUT="$(git submodule update --init --recursive 2>&1)"; then
            log fail "submodule update failed: $(git_said "$SUBMODULE_OUT")"
            exit 1
          fi
        fi
        restore_submodules
        ''}

        ${lib.optionalString repo.autoPush ''
        if ! PUSH_OUT="$(git push 2>&1)"; then
          log fail "push failed: $(git_said "$PUSH_OUT")"
          exit 1
        fi
        ''}

        log success "sync complete"
      '';
    };
in
{
  options.services.git-sync = {
    fallbackDelay = lib.mkOption {
      type = lib.types.str;
      default = "2min";
      description = "How long after login the first sync of each repo runs.";
    };

    logPath = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/.local/share/matrix/${hostName}/git-sync.json";
      description = ''
        File every git-sync event is appended to, one JSON record per line.

        The journal still gets the same events under -t matrix-git-sync;
        this is what survives journald's retention and what `matrix log`
        reads once this path is listed in
        `services.matrix.logPaths` on the NixOS side (read
        through `config.home-manager.users.<name>.services.git-sync.logPath`,
        same as fct and storage-manager — both home-manager modules whose
        options don't hang off the NixOS config root).
      '';
    };

    repos = lib.mkOption {
      default = [ ];
      description = ''
        Git repositories to keep in sync.

        Listed in the host file.
      '';
      example = lib.literalExpression ''
        [
          {
            name = "example-repo";
            url = "git@github.com:by-architect/example-repo.git";
            path = "''${config.home.homeDirectory}/Projects/example-repo";
            interval = "30min";
            autoPull = true;
            autoCommit = false;
            autoPush = false;
          }
        ]
      '';
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Repo identifier — becomes the unit name and appears in `matrix log` / the journal.";
          };
          url = lib.mkOption {
            type = lib.types.str;
            description = "Git remote to clone from when `path` doesn't exist yet, and the default push/pull remote after that.";
          };
          path = lib.mkOption {
            type = lib.types.str;
            description = "Local directory this repo lives in. Cloned here automatically if missing.";
          };
          branch = lib.mkOption {
            type = lib.types.str;
            default = "";
            description = "Branch to clone. Empty defers to the remote's default branch.";
          };
          interval = lib.mkOption {
            type = lib.types.str;
            default = "30min";
            description = "How often to run, as a systemd time span.";
          };
          autoPull = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Pull on every run. By default use `git pull --rebase --autostash`
              and abort the rebase on conflicts.
            '';
          };
          fastForwardOnly = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Only fast-forward on pull. With a branch set, pull that branch
              directly from url and skip runs on other branches.
            '';
          };
          autoCommit = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Commit whatever is sitting dirty before pulling, with
              `commitMessage`. Off by default — a repo whose changes should
              stay reviewed before committing should leave this false and
              rely on autoPull/autoPush alone.
            '';
          };
          autoPush = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              `git push` on every run. Independent of autoCommit: a repo you
              commit to by hand can still be auto-pushed, and one that only
              auto-commits without this set just accumulates local commits.
            '';
          };
          commitMessage = lib.mkOption {
            type = lib.types.str;
            default = "chore: auto-sync";
            description = "Commit message used by autoCommit.";
          };
          minFreeSpaceMB = lib.mkOption {
            type = lib.types.int;
            default = 1024;
            description = ''
              Refuse to clone/pull/commit/push if this repo's filesystem has
              less than this much free space, in megabytes. Checked against
              the nearest existing ancestor of `path`, so it works before
              the repo is cloned too. 0 disables the check for this repo.
            '';
          };
        };
      });
    };
  };

  config = {
    systemd.user.services = builtins.listToAttrs (map
      (repo: lib.nameValuePair "git-sync-${repo.name}" {
        Unit.Description = "git-sync: ${repo.name}";
        Service = {
          Type = "oneshot";
          ExecStart = "${mkRunner repo}/bin/git-sync-${repo.name}";
          SyslogIdentifier = "matrix-git-sync";
        };
      })
      cfg.repos);

    systemd.user.timers = builtins.listToAttrs (map
      (repo: lib.nameValuePair "git-sync-${repo.name}" {
        Unit.Description = "Run git-sync (${repo.name}) periodically";
        Timer = {
          OnBootSec = cfg.fallbackDelay;
          OnUnitActiveSec = repo.interval;
          RandomizedDelaySec = "1min";
          Persistent = true;
        };
        Install.WantedBy = [ "timers.target" ];
      })
      cfg.repos);
  };
}
