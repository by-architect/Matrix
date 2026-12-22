# fct file operations: builds fct-cp, fct-mv, fct-rm and fct-trash.
# Part of the fct module (default.nix); not switched on by itself.
{ config, pkgs, lib, hostName, ... }:

let
  fct = import ./lib.nix {
    inherit pkgs lib hostName;
    logPath = config.programs.fct.logPath;
  };
in
{
  home.packages = [
    (fct.mkApp {
      name = "fct-cp";
      text = import ./cp-script.nix { };
      runtimeInputs = with pkgs; [ rsync ];
    })

    (fct.mkApp {
      name = "fct-mv";
      text = import ./mv-script.nix { };
      runtimeInputs = with pkgs; [ rsync findutils ];
    })

    (fct.mkApp {
      name = "fct-rm";
      text = import ./rm-script.nix { };
      runtimeInputs = with pkgs; [ rsync findutils ];
    })

    (fct.mkApp {
      name = "fct-trash";
      text = import ./trash-script.nix { };
      description = "what fct-rm moved aside";
      usage = "fct-trash <command>";
      help = [
        {
          section = "Commands";
          items = [
            { action = "list"; desc = "Every trashed entry, newest first"; }
            { action = "restore <n|name>"; desc = "Put entry <n> back where it came from"; }
            { action = "empty"; desc = "Permanently delete everything"; }
            { action = "empty --older-than 30d"; desc = "Permanently delete entries older than 30 days"; }
          ];
        }
      ];
      runtimeInputs = with pkgs; [ findutils gnugrep ];
    })
  ];
}
