# ghostty — the Ghostty terminal, with its colors and key binds.
#
# How it works:
#   1. Reads the current colors and font size with config-file.
#   2. It sets the terminal's 16 ANSI colors, so terminal
#      tools (matrix, security-manager, …) match it without any hex values.
#   3. Its key binds are below (keybind); tmux's chords are left to tmux.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/ghostty ];
{ config, lib, pkgs, ... }:

let
  # Ghostty takes these keys by default, but tmux needs them, so they are unbound.
  digits = [ "1" "2" "3" "4" "5" "6" "7" "8" "9" ];
  passthrough =
    map (n: "alt+${n}=unbind") digits
    ++ map (n: "ctrl+alt+${n}=unbind") digits
    ++ map (k: "alt+shift+${k}=unbind") [ "r" "j" "k" "s" ]
    ++ [ "ctrl+enter=unbind" ];

  palette = import ../../theme/palette.nix;
  colors = lib.imap0 (i: color: "palette = ${toString i}=${color}") (palette.terminalColors palette);
in
{
  imports = [ ../../theme ];

  config = {
    programs.matrix-theme.templates."ghostty.conf" = pkgs.writeText "ghostty-theme" ''
      font-size = @fontSize@
      background = @ui.bg@
      foreground = @ui.fg@
      cursor-color = @ui.cursor@
      selection-background = @ui.selectionBg@
      selection-foreground = @ui.selectionFg@
      ${lib.concatStringsSep "\n" colors}
    '';

    programs.ghostty = {
      enable = true;

      settings = {
        macos-option-as-alt = "left";

        config-file = "?${config.xdg.configHome}/matrix/theme/current/ghostty.conf";
        adjust-cell-height = "40%";

        confirm-close-surface = false;

        keybind = [
          # Splits
          "alt+shift+o=new_split:right"  # Split to the right
          "alt+shift+b=new_split:down"  # Split downwards
          "alt+shift+l=goto_split:next"  # Focus the next split
          "alt+shift+h=goto_split:previous"  # Focus the previous split

          # Tabs
          "alt+shift+t=new_tab"  # Open a new tab
          "alt+shift+w=close_surface"  # Close the current split or tab

          # General
          "ctrl+alt+0=reload_config"  # Reload the Ghostty config
        ] ++ passthrough;
      };
    };
  };
}
