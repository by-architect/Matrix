# inotify — runs a command whenever a watched file or folder changes.
#
# How it works:
#   1. Each entry in `watches` becomes its own user service,
#      matrix-inotify-<name>, running `inotifywait -m` on its path.
#   2. Every event runs the command, with the changed file as "$1", the
#      event names as "$2", and (with trackMoves) the name a renamed file had
#      before as "$3".
#   3. Each run is logged to the journal (tag matrix-inotify) and to logPath.
#   4. The desktop's own watches (e.g. Downloads to clipboard) are declared in
#      desktop/main/default.nix.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/inotify ];
{ config, pkgs, lib, hostName, ... }:
let
  cfg = config.services.inotify;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  # PATH for the command: the watch's packages, then the user and system
  # profiles, so it sees roughly what a terminal sees.
  commandPath = watch:
    lib.concatStringsSep ":" (
      [ (lib.makeBinPath (watch.packages ++ [ pkgs.coreutils ])) ]
      ++ [
        "${config.home.profileDirectory}/bin"
        "/run/wrappers/bin"
        "/run/current-system/sw/bin"
      ]
    );

  mkWatchScript = watch:
    let
      # trackMoves needs every MOVED_FROM, to pair it with its MOVED_TO.
      wantsMovedFrom = builtins.elem "moved_from" watch.events;
      allEvents = watch.events ++ lib.optional (watch.trackMoves && !wantsMovedFrom) "moved_from";
      eventArgs = lib.concatMapStringsSep " " (e: "-e ${lib.escapeShellArg e}") allEvents;
      excludeRegex = "(${lib.concatStringsSep "|" watch.excludes})";
      # With trackMoves the script checks `excludes` itself, after noting the
      # move: inotifywait would drop the hidden name's MOVED_FROM as well.
      excludeArgs = lib.optionalString (watch.excludes != [ ] && !watch.trackMoves)
        "--exclude ${lib.escapeShellArg excludeRegex}";

      # `set -e` in front of the declared command, so one that fails halfway
      # is logged as a failure rather than as the success of whichever line
      # happened to run last.
      commandText = "set -eo pipefail\n" + watch.command;
    in
    printer.mkApp {
      name = "inotify-${watch.name}";
      description = "Run a command whenever ${watch.path} changes.";
      usage = "inotify-${watch.name}   (run by its user unit)";
      runtimeInputs = with pkgs; [ inotify-tools coreutils ];
      # SC2016: the command is stored as a literal on purpose. Its "$1" is
      # expanded by bash when the command runs, not here.
      excludeShellChecks = [ "SC2016" ];
      preamble = ''
        MATRIX_LOG_HOST="${hostName}"
        MATRIX_LOG_FILE="${cfg.logPath}"
      '';
      text = ''
        # Started by its unit, with no arguments. Asked for help, it says what
        # it is instead of watching.
        if help_wanted "$@"; then help_output; exit 0; fi

        # The declared command, and the PATH it runs with. Held in variables
        # rather than pasted into the pipeline below so that shellcheck reads
        # this script and not the command someone wrote in a host's options —
        # the command is data here, and it is bash that parses it, once, at
        # the moment an event arrives.
        COMMAND=${lib.escapeShellArg commandText}
        COMMAND_PATH=${lib.escapeShellArg (commandPath watch)}

        log() { local st="$1"; shift; log_output --journal --tag matrix-inotify --service inotify --command watch --status "$st" --name "${watch.name}" --log "$*"; }
        file_log() { local st="$1" file="$2"; shift 2; log_output --journal --tag matrix-inotify --service inotify --command run --status "$st" --name "${watch.name}" --source "$file" --log "$*"; }

        if [ ! -e ${lib.escapeShellArg watch.path} ]; then
          log fail "${watch.path} does not exist — nothing to watch"
          exit 1
        fi

        ${lib.optionalString watch.graphical ''
        # The Wayland socket, for a command that talks to the compositor.
        #
        # This unit is WantedBy=default.target and the user lingers, so the
        # watcher is usually older than the session its command needs, and the
        # `systemctl --user import-environment` in Hyprland's exec-once list
        # only reaches units started after it. Resolving per event rather than
        # once at startup is also what lets the watch survive a logout and a
        # new session with a different socket.
        resolve_wayland() {
          local runtime="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" socket
          if [ -n "''${WAYLAND_DISPLAY:-}" ] && [ -S "$runtime/$WAYLAND_DISPLAY" ]; then
            return 0
          fi
          for socket in "$runtime"/wayland-[0-9]*; do
            [ -S "$socket" ] || continue
            WAYLAND_DISPLAY="''${socket##*/}"
            export WAYLAND_DISPLAY
            return 0
          done
          return 1
        }
        ''}

        run_command() {
          local file="$1" events="$2" from="$3" output status
          ${lib.optionalString watch.graphical ''
          if ! resolve_wayland; then
            file_log skip "$file" "$events — no Wayland session to run the command in"
            return 0
          fi
          ''}

          # $0 is the watch name (so the command's own error messages say
          # which watch they came from), $1 the file, $2 the events, $3 where
          # a renamed file came from (trackMoves; empty otherwise).
          if output="$(PATH="$COMMAND_PATH" ${pkgs.bash}/bin/bash -c "$COMMAND" ${lib.escapeShellArg "matrix-inotify-${watch.name}"} "$file" "$events" "$from" 2>&1)"; then
            file_log success "$file" "$events''${output:+ — $output}"
          else
            status=$?
            file_log fail "$file" "$events — exit $status''${output:+: $output}"
          fi
        }

        log started "watching ${watch.path}"

        # stdout is the event stream; inotifywait's own chatter ("Setting up
        # watches...") and any startup failure go to stderr, and from there to
        # this unit's journal. If it fails to start at all the pipeline ends,
        # the script exits non-zero, and systemd restarts it — see the unit.
        #
        # '%e %c %w%f': event names and the move cookie never contain a space
        # and filenames do, so splitting on the first two is the only split
        # that cannot be ambiguous. The cookie pairs a MOVED_FROM with its
        # MOVED_TO (0 for every other event).
        ${lib.optionalString watch.trackMoves ''
        EXCLUDE_RE=${lib.escapeShellArg (lib.optionalString (watch.excludes != [ ]) excludeRegex)}
        declare -A moved_from=()
        ''}
        inotifywait --monitor ${lib.optionalString watch.recursive "--recursive "}--format '%e %c %w%f' ${eventArgs} ${excludeArgs} ${lib.escapeShellArg watch.path} |
          while IFS= read -r line; do
            events="''${line%% *}"
            rest="''${line#* }"
            file="''${rest#* }"
            from=""
            ${lib.optionalString watch.trackMoves ''
            cookie="''${rest%% *}"
            case ",$events," in
              *,MOVED_FROM,*)
                # Bounded: a file moved out of the folder never gets its
                # MOVED_TO, so its entry would stay forever.
                [ "''${#moved_from[@]}" -lt 256 ] || moved_from=()
                moved_from[$cookie]="$file"
                ${lib.optionalString (!wantsMovedFrom) "continue"}
                ;;
              *,MOVED_TO,*)
                from="''${moved_from[$cookie]:-}"
                unset "moved_from[$cookie]"
                ;;
            esac
            if [ -n "$EXCLUDE_RE" ] && [[ "$file" =~ $EXCLUDE_RE ]]; then
              continue
            fi
            ''}
            run_command "$file" "$events" "$from"
          done
      '';
    };

  unitName = watch: "matrix-inotify-${watch.name}";
in
{
  options.services.inotify = {
    retryDelay = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "How long systemd waits before restarting a watcher that died.";
    };

    logPath = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/.local/share/matrix/${hostName}/inotify.json";
      description = ''
        Log file that gets one JSON line per event.

        The journal gets the same events (tag matrix-inotify); this file
        outlives the journal's retention. The `matrix log` command reads it
        once the path is listed in services.matrix.logPaths.
      '';
    };

    watches = lib.mkOption {
      default = [ ];
      description = ''
        The watches to run: a path and a command each.
        Each one becomes its own `matrix-inotify-<name>` user service.
      '';
      example = lib.literalExpression ''
        [
          {
            name = "downloads-to-clipboard";
            path = "/home/sam/Downloads";
            events = [ "close_write" "moved_to" ];
            graphical = true;
            packages = [ pkgs.wl-clipboard ];
            command = "wl-copy < \"$1\"";
          }
        ]
      '';
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Short name, used in the service name and in the logs.";
          };

          path = lib.mkOption {
            type = lib.types.str;
            description = ''
              Folder or file to watch.
              A folder reports events for the files directly inside it (see
              `recursive` for the whole tree). A missing path makes the
              watcher fail; it is not created.
            '';
          };

          command = lib.mkOption {
            type = lib.types.lines;
            description = ''
              Shell code run on every event (bash, with set -eo pipefail).

              `"$1"` is the full path of the changed file, `"$2"` the
              comma-separated event names ("CLOSE_WRITE,CLOSE", "MOVED_TO", …)
              and `"$3"` the path a renamed file had before (`trackMoves`).
              Its output and exit status are logged for you. PATH is `packages`
              plus the user and system profiles, so list what the command
              needs in `packages`.
            '';
          };

          events = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ "close_write" "moved_to" "create" ];
            description = ''
              The inotify events that run the command.

              The default means "a file arrived": written and closed, moved
              in, or created. Drop `create` for files written slowly (like
              downloads): it fires as soon as the empty file appears. Add
              `delete` and `moved_from` to react to files leaving.
            '';
          };

          recursive = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Watch the whole tree below `path`, not just its top level.
              Off by default: inotify needs one watch per folder, and the
              per-user limit (fs.inotify.max_user_watches) is finite.
            '';
          };

          excludes = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "\\.(part|crdownload)$" "/\\." ];
            description = ''
              Regexes (POSIX extended) for paths to ignore.
              A matching path runs nothing. Use it to skip the temporary files
              a program writes before the real one.
            '';
          };

          trackMoves = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Tell the command what a renamed file was called before, as "$3".

              For MOVED_TO, "$3" is the path the file had before the rename
              when that was in the watched folder too; empty otherwise. Sync
              tools (rsync, Syncthing) write a hidden temporary file and
              rename it when done, so this tells their copies apart from
              downloads. `excludes` still apply.
            '';
          };

          packages = lib.mkOption {
            type = lib.types.listOf lib.types.package;
            default = [ ];
            description = "Packages to put on PATH for the command, ahead of the profiles.";
          };

          graphical = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = ''
              Set to true if the command needs the desktop session.
              For example a clipboard tool or a notification. WAYLAND_DISPLAY
              is found before each run; an event that arrives while no session
              is running is logged as skipped.
            '';
          };
        };
      });
    };
  };

  config = {
    home.packages = [ pkgs.inotify-tools ];

    # home-manager units use systemd's own section names (Unit/Service/Install).
    systemd.user.services = builtins.listToAttrs (map
      (watch: lib.nameValuePair (unitName watch) {
        Unit = {
          Description = "inotify watch: ${watch.name} (${watch.path})";
          # A watcher that cannot start (path gone, watch limit hit) retries a
          # few times, then stays failed instead of restarting forever. These
          # two belong in [Unit], not [Service].
          StartLimitBurst = 5;
          StartLimitIntervalSec = 300;
        } // lib.optionalAttrs watch.graphical {
          # Ordering only, not WantedBy: this session never reaches
          # graphical-session.target (see desktop/main/hyprland/general.nix),
          # so the command finds the Wayland socket itself.
          After = [ "graphical-session.target" ];
        };
        Service = {
          Type = "simple";
          ExecStart = "${mkWatchScript watch}/bin/inotify-${watch.name}";
          # What `matrix log` selects on. Set explicitly because journalctl -u
          # cannot match user units from outside the user session, while -t
          # matches the record either way.
          SyslogIdentifier = "matrix-inotify";
          Restart = "on-failure";
          RestartSec = cfg.retryDelay;
        };
        # The user manager's default.target: reached at boot here, because
        # every user lingers, so watches run before anyone logs in.
        Install.WantedBy = [ "default.target" ];
      })
      cfg.watches);
  };
}
