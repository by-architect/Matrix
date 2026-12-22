# fct transfers: builds fct-scp (through rsync over SSH), fct-rsync and
# fct-git-clone. Part of the fct module (default.nix).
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
      name = "fct-scp";
      text = import ./scp-script.nix { };
      runtimeInputs = with pkgs; [ rsync openssh ];
    })

    (fct.mkApp {
      name = "fct-rsync";
      text = import ./rsync-script.nix { };
      runtimeInputs = with pkgs; [ rsync openssh ];
    })

    (fct.mkApp {
      name = "fct-git-clone";
      text = import ./git-clone-script.nix { };
      runtimeInputs = with pkgs; [ git ];
    })
  ];
}
