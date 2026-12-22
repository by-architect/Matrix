# lib — builds an fct wrapper: the shared printer library, then fct's own
# library (lib-script.nix), then the wrapper's script, as one checked
# program (shellcheck runs at build time).
{ pkgs, lib, hostName, logPath }:

let
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
in
rec {
  # Injected above the fct library. fct events go to two sinks from the
  # one log_output call in lib-script.nix: the journal through the tag below,
  # and the JSON file at MATRIX_LOG_FILE.
  #
  # The file path is overridable for the same reason the tag is — the smoke
  # tests exercise real wrappers, so their events are real events, and without
  # somewhere else to put them they accumulate in the live log forever under a
  # fake host name.
  #
  # FCT_SHIM_ACTIVE: a wrapper already logs what it does, so neither it nor
  # anything it starts goes through the PATH shims (everywhere.nix) again.
  preamble = ''
    export FCT_SHIM_ACTIVE=1
    FCT_HOST="${hostName}"
    MATRIX_LOG_HOST="${hostName}"
    FCT_LOG_TAG="''${FCT_LOG_TAG_OVERRIDE:-matrix-fct}"
    MATRIX_LOG_FILE="''${FCT_LOG_FILE_OVERRIDE:-${logPath}}"
  '';

  mkApp =
    { name
    , text
    , description ? ""
    , usage ? ""
    , help ? [ ]
    , runtimeInputs ? [ ]
    , excludeShellChecks ? [ ]
    }:
    printer.mkApp {
      inherit name text description usage help excludeShellChecks;
      preamble = preamble;
      runtimeInputs = [ pkgs.coreutils pkgs.jq pkgs.systemd ] ++ runtimeInputs;
      extraLibs = [ (import ./lib-script.nix { }) ];
    };
}
