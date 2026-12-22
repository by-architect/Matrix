# fct downloads: builds fct-curl, fct-wget (both through aria2c),
# fct-aria2c and fct-torrent. Part of the fct module (default.nix).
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
      name = "fct-curl";
      text = import ./curl-script.nix { };
      runtimeInputs = with pkgs; [ aria2 curl ];
    })

    (fct.mkApp {
      name = "fct-wget";
      text = import ./wget-script.nix { };
      runtimeInputs = with pkgs; [ aria2 wget ];
    })

    (fct.mkApp {
      name = "fct-aria2c";
      text = import ./aria2c-script.nix { };
      runtimeInputs = with pkgs; [ aria2 ];
    })

    (fct.mkApp {
      name = "fct-torrent";
      text = import ./torrent-script.nix { };
      runtimeInputs = with pkgs; [ aria2 ];
    })
  ];
}
