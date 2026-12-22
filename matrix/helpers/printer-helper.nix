# printer-helper — the standard way to build a shell command in this repo.
#
# `mkApp` joins into one script: the colors and the declared help, the shared
# library (printer-helper-lib.nix), any extra libraries, then the tool's own
# text (usually a <name>-script.nix file). Being one script, shellcheck checks
# all of it when it is built. `renderHelp` gives the same help as plain text,
# for zsh functions.
{ pkgs, lib }:

let
  printerLib = import ./printer-helper-lib.nix { };

  # The colors every command prints in: terminal color numbers, not hex, so they read well over SSH
  # in any terminal. muted and dim are greys from the 256-color ramp, the same in every terminal.
  colors = ''
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_ACCENT=$'\033[36m'
    C_DIM=$'\033[38;5;245m'
    C_ERROR=$'\033[31m'
    C_HEADING=$'\033[35m'
    C_INFO=$'\033[34m'
    C_MUTED=$'\033[38;5;247m'
    C_SUCCESS=$'\033[32m'
    C_WARNING=$'\033[33m'
    export C_RESET C_BOLD C_ACCENT C_DIM C_ERROR C_HEADING C_INFO C_MUTED C_SUCCESS C_WARNING
  '';
in
rec {
  # A topic is a subcommand with a help screen of its own — `matrix log` as
  # well as `matrix`. Declared with the same attributes as the tool itself, so
  # there is one shape to learn and `--help --json` returns the whole tree
  # rather than only the top level.
  #
  # Topics nest: a topic may have `topics` of its own, so `matrix security
  # shield vpn -h` is a screen like any other. A word with no topic of its own
  # still gets a screen: help_output builds one from the lines that start with
  # it (see printer-helper-lib), so only a command with more to say than one
  # line needs a topic.
  helpTopic = topic: {
    inherit (topic) name;
    description = topic.description or "";
    usage = topic.usage or "";
    sections = map
      (section: {
        inherit (section) section;
        items = map (item: { inherit (item) action desc; }) section.items;
      })
      (topic.help or [ ]);
    paths = map
      (entry: { inherit (entry) name path; desc = entry.desc or ""; })
      (topic.paths or [ ]);
    topics = map helpTopic (topic.topics or [ ]);
  };

  # The declared help, as the JSON that the library's help_output renders.
  # One definition drives both the screen and --help --json.
  #
  # The tool itself is the root topic, so the root and every topic below it
  # have the same shape — `paths`, where the tool reads and writes, included:
  # declared here so `--help` can answer "where does this actually put
  # things" from the running binary rather than from documentation that can
  # drift away from the module.
  helpSpec =
    { name
    , description ? ""
    , usage ? ""
    , help ? [ ]
    , paths ? [ ]
    , topics ? [ ]
    }:
    builtins.toJSON (helpTopic { inherit name description usage help paths topics; });

  # The same help screen, rendered at build time instead of at runtime.
  #
  # mkApp's tools carry MATRIX_HELP_SPEC and render it with jq, but not every
  # command in this repo is a binary — `fct`, `pm` and `gt` are zsh functions
  # defined inside programs.zsh, with no script file and no jq to call. They
  # declare help with the same attribute shape and get this instead, so there
  # is still exactly one description of a command in the tree.
  #
  # Plain text, no color: it goes into a heredoc.
  renderHelp =
    { name
    , description ? ""
    , usage ? ""
    , help ? [ ]
    , paths ? [ ]
    }:
    let
      actions = lib.concatMap (section: map (item: item.action) section.items) help
        ++ map (entry: entry.name) paths;
      width = lib.foldl' (acc: action: lib.max acc (lib.stringLength action)) 0 actions;
      pad = action: action + lib.concatStrings
        (lib.genList (_: " ") (width - lib.stringLength action));

      header = lib.optionalString (description != "") "${name} — ${description}\n\n";
      usageLine = lib.optionalString (usage != "") "Usage: ${usage}\n";

      renderSection = section:
        "\n${section.section}\n"
        + lib.concatMapStrings
          (item: "  ${pad item.action}  ${item.desc}\n")
          section.items;

      renderPaths = lib.optionalString (paths != [ ])
        ("\nPaths\n" + lib.concatMapStrings
          (entry:
            "  ${pad entry.name}  ${entry.path}\n"
            + lib.optionalString (entry ? desc && entry.desc != "")
              "  ${pad ""}  ${entry.desc}\n")
          paths);
    in
    header + usageLine + lib.concatMapStrings renderSection help + renderPaths;

  mkApp =
    { name
    , text
    , description ? ""
    # The name the help screen shows, when it differs from the binary name:
    # a tool folded under `matrix` is still its own binary, but its --help
    # must say `matrix sync`, not `sync-backup-manager`.
    , displayName ? name
    , usage ? ""
    , help ? [ ]
    , paths ? [ ]
    , topics ? [ ]
    , preamble ? ""
    , extraLibs ? [ ]
    , runtimeInputs ? [ ]
    , excludeShellChecks ? [ ]
    }:
    let
      # Bound here because the writeShellApplication attrset below has its own
      # `text` attribute, and reading `text` next to it is needlessly subtle.
      script = text;

      # Read through a store file rather than inlining the JSON into a quoted
      # shell assignment, so a description containing a quote or an apostrophe
      # cannot break the script.
      helpFile = pkgs.writeText "${name}-help.json"
        (helpSpec { inherit description usage help paths topics; name = displayName; });

      generated = ''
        MATRIX_HELP_SPEC="$(cat ${helpFile})"

        ${colors}
      '';

      # runtimeInputs puts this tool's own coreutils first on PATH, which would
      # hide the fct shims (matrix/home/fct/everywhere.nix). When
      # the user has them, put them back in front so the cp/mv/rm this tool
      # runs are logged too. After the preamble, so fct's own wrappers (which
      # set FCT_SHIM_ACTIVE there) are left alone; never for root.
      fctShims = ''
        if [ -z "''${FCT_DISABLE:-}" ] && [ -z "''${FCT_SHIM_ACTIVE:-}" ] && [ "''${EUID:-0}" != 0 ] \
          && [ -e "''${HOME:-/nonexistent}/.local/share/fct/bin/.fct-shims" ]; then
          PATH="$HOME/.local/share/fct/bin:$PATH"
        fi
      '';
    in
    pkgs.writeShellApplication {
      inherit name;
      # util-linux for `logger --journald`, which log_output uses to write
      # structured journal fields. Every tool gets it because every tool can
      # log; see the journal section of printer-helper-lib.
      runtimeInputs = [ pkgs.coreutils pkgs.jq pkgs.util-linux ] ++ runtimeInputs;
      # SC2034 (unused variable) and SC2329 (function never invoked): the
      # shared libraries are concatenated into every tool, so any given tool
      # necessarily leaves some helpers and some color vars untouched.
      #
      # SC2119/SC2120 (function takes arguments but is called without any):
      # `help_output` takes an optional topic, and most tools call it bare
      # for their own screen. That is the intended use, not an oversight.
      excludeShellChecks = [ "SC2034" "SC2329" "SC2119" "SC2120" ] ++ excludeShellChecks;
      text =
        generated
        + preamble
        + fctShims
        + printerLib
        + lib.concatStrings extraLibs
        + script;
    };
}
