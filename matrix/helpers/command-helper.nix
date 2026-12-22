# command-helper — runs one shell command that a host declared, and logs it.
#
# Nothing uses it now (the startup and shutdown command modules were removed).
# `mkRunner` turns one { name, command, packages } entry into a small program
# that runs the command with a terminal-like PATH and logs its result.
{ pkgs, lib }:

let
  printer = import ./printer-helper.nix { inherit pkgs lib; };
in
rec {
  # What the command sees on PATH: the packages it declared, then the user's
  # own profile and the system one. A declared command is a line someone would
  # otherwise have typed in a terminal, so it should see roughly what a
  # terminal sees — `notify-send` and `tmux` are on PATH there without anyone
  # having to name them. `packages` is what pins the ones it actually depends
  # on, so it keeps working if a profile stops installing something.
  commandPath = { packages, profileDirectory }:
    lib.concatStringsSep ":" [
      (lib.makeBinPath (packages ++ [ pkgs.coreutils ]))
      "${profileDirectory}/bin"
      "/run/wrappers/bin"
      "/run/current-system/sw/bin"
    ];

  # One declared command, as a binary the unit can point at.
  #
  # `service` is the log's service field and the journal tag suffix, so a
  # startup command and a shutdown command are told apart in `matrix log`
  # without reading the unit name.
  mkRunner =
    { service
    , entry
    , hostName
    , logPath
    , profileDirectory
    }:
    printer.mkApp {
      name = "matrix-${service}-${entry.name}";
      description = "Run the ${service} command ${entry.name}.";
      usage = "matrix-${service}-${entry.name}   (run by its unit)";
      runtimeInputs = with pkgs; [ coreutils ];
      # SC2016 (expressions don't expand in single quotes): the declared
      # command is assigned to COMMAND as a literal on purpose. It is data
      # here — bash parses it once, when the unit runs it — not something this
      # script should expand at assignment time.
      excludeShellChecks = [ "SC2016" ];
      preamble = ''
        MATRIX_LOG_HOST="${hostName}"
        MATRIX_LOG_FILE="${logPath}"
      '';
      text = ''
        # Started by its unit, with no arguments. Asked for help, it says what
        # it is instead of running the command.
        if help_wanted "$@"; then help_output; exit 0; fi

        # Held in variables rather than pasted into the call below so that shellcheck
        # reads this script and not the command someone wrote in a host's options.
        # (A comment line cannot start with the word "shellcheck" - shellcheck's own
        # directive parser reads that as an attempted, and here malformed, directive.)
        #
        # `set -eo pipefail` in front of it, so a command that fails halfway is
        # logged as a failure rather than as the success of whichever line
        # happened to run last.
        COMMAND=${lib.escapeShellArg ("set -eo pipefail\n" + entry.command)}
        COMMAND_PATH=${lib.escapeShellArg (commandPath {
          inherit (entry) packages;
          inherit profileDirectory;
        })}

        log() {
          local st="$1"; shift
          log_output --journal --tag matrix-${service} \
            --service ${service} --command run --status "$st" \
            --name ${lib.escapeShellArg entry.name} --log "$*"
        }

        log started "running"

        # $0 is this entry's name, so the command's own error messages say
        # which entry they came from. Its output and exit status are logged,
        # so the command does not need to log anything itself.
        if output="$(PATH="$COMMAND_PATH" ${pkgs.bash}/bin/bash -c "$COMMAND" \
          ${lib.escapeShellArg "matrix-${service}-${entry.name}"} 2>&1)"; then
          log success "done''${output:+ — $output}"
        else
          status=$?
          log fail "exit $status''${output:+: $output}"
          exit "$status"
        fi
      '';
    };
}
