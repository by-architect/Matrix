# The desktop writes only to the user's configuration folder. Activation reads
# private values from the in-memory vault copy, keeping them out of the Nix store.
{ config, inputs, lib, pkgs, ... }:
{
  imports = [ inputs.dms.homeModules.dank-material-shell ];

  programs.dank-material-shell = {
    enable = true;
    systemd.enable = true;
  };

  # Home Manager removes the previous generation's links before we seed local files.
  home.activation.dankMaterialSettings = config.lib.dag.entryAfter [ "linkGeneration" ] ''
    $DRY_RUN_CMD ${pkgs.python3}/bin/python3 -I ${./seed.py} ${./defaults} \
      ${lib.escapeShellArg "${config.xdg.configHome}/DankMaterialShell"}
  '';
}
