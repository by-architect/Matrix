# Use the same tracked file operations as the desktop. Only the viewer
# differs here because OpenShell has no host journal or matrix command.
{ pkgs, lib, state }:
let
  logPath = "${state}/fct.json";
  args = {
    inherit pkgs lib;
    hostName = "assistant";
    config.programs.fct.logPath = logPath;
  };
  files = (import ../../home/fct/file-ops.nix args).home.packages;
  transfers = (import ../../home/fct/transfer.nix args).home.packages;
  viewer = pkgs.writeShellApplication {
    name = "fct";
    text = ''
      case "''${1:-}" in
        status)
          for item in "''${XDG_RUNTIME_DIR:-/tmp}"/matrix/fct/*.json; do
            if [[ -f "$item" ]]; then jq -c . "$item"; fi
          done ;;
        log)
          if [[ -f ${logPath} ]]; then tail -n 100 ${logPath}; fi ;;
        cp|rsync) op="$1"; shift; exec "fct-$op" "$@" ;;
        *) echo "Usage: fct status | log | cp | rsync" ;;
      esac
    '';
  };
in [ viewer ] ++ lib.filter (pkg: builtins.elem (lib.getName pkg) [ "fct-cp" "fct-rsync" ]) (files ++ transfers)
