# theme — per-user colors and terminal settings for the imported apps.
# Home Manager owns the registry. The selected profile belongs to the user.
#
# Use it:      in home-manager.users.<user>: imports = [ …/modules/home-manager/theme ];
# Apps import it themselves and register files, for example
#   programs.matrix-theme.templates."example.conf" =
#     pkgs.writeText "example.conf" "background=@ui.bg@";
# Read it from ${config.xdg.configHome}/matrix/theme/current/example.conf.
{ config, lib, pkgs, ... }:
{
  options.programs.matrix-theme.templates = lib.mkOption {
    type = lib.types.attrsOf lib.types.path;
    default = { };
    internal = true;
    description = "Templates keyed by module and file extension. Each app registers its own files.";
  };

  config = {
    xdg.configFile."matrix/theme/templates.json".text =
      builtins.toJSON config.programs.matrix-theme.templates;

    # Also render newly imported apps and updated templates on a rebuild.
    home.activation.matrixTheme = config.lib.dag.entryAfter [ "linkGeneration" ] ''
      $DRY_RUN_CMD env XDG_CONFIG_HOME=${lib.escapeShellArg config.xdg.configHome} \
        ${pkgs.python3}/bin/python3 -I ${./.}/theme.py activate
    '';
  };
}
