# jetbrains — the JetBrains Toolbox, with Vim keys for its IDEs.
#
# How it works:
#   1. Installs the JetBrains Toolbox (`package`), which installs and updates the IDEs.
#   2. Links keymaps/ideavimrc to ~/.ideavimrc, for the IdeaVim plugin.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/jetbrains ];
{ lib, config, pkgs, ... }:

let
  cfg = config.programs.jetbrains;
in
{
  options.programs.jetbrains = {
    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.jetbrains-toolbox;
      defaultText = lib.literalExpression "pkgs.jetbrains-toolbox";
      description = "The JetBrains Toolbox to install; a host may set its own copy.";
    };
  };

  config = {
    home.packages = [ cfg.package ];

    home.file.".ideavimrc" = {
      source = ./keymaps/ideavimrc;
    };
  };
}
