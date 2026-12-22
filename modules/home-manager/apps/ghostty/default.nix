# ghostty — the Ghostty terminal, with its colors and key binds.
#
# How it works:
#   1. Its colors are below (ansi, ui).
#   2. It sets the terminal's 16 ANSI colors, so terminal
#      tools (matrix, security-manager, …) match it without any hex values.
#   3. Its key binds are below (keybind); tmux's chords are left to tmux.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/ghostty ];
{ config, lib, ... }:

let
  # Ghostty takes these keys by default, but tmux needs them, so they are unbound.
  digits = [ "1" "2" "3" "4" "5" "6" "7" "8" "9" ];
  passthrough =
    map (n: "alt+${n}=unbind") digits
    ++ map (n: "ctrl+alt+${n}=unbind") digits
    ++ map (k: "alt+shift+${k}=unbind") [ "r" "j" "k" "s" ]
    ++ [ "ctrl+enter=unbind" ];

  # Its colors (dark).
  ansi = {
    black = "#3f4451";
    blue = "#4aa5f0";
    brightBlack = "#4f5666";
    brightBlue = "#4dc4ff";
    brightCyan = "#4cd1e0";
    brightGreen = "#a5e075";
    brightMagenta = "#de73ff";
    brightRed = "#ff616e";
    brightWhite = "#ffffff";
    brightYellow = "#f0a45d";
    cyan = "#42b3c2";
    green = "#8cc265";
    magenta = "#c162de";
    red = "#e05561";
    white = "#e6e6e6";
    yellow = "#d18f52";
  };
  ui = {
    bg = "#232324";
    cursor = "#2a7a7a";
    fg = "#c6c6c6";
    selectionBg = "#4a4d56";
    selectionFg = "#c6c6c6";
  };
in
{
  config = {
    programs.ghostty = {
      enable = true;

      settings = {
        macos-option-as-alt = "left";

        font-size = 12;
        adjust-cell-height = "40%";

        confirm-close-surface = false;

        background = ui.bg;
        foreground = ui.fg;
        cursor-color = ui.cursor;
        selection-background = ui.selectionBg;
        selection-foreground = ui.selectionFg;

        # palette = 0=#... through 15=#..., in the standard ANSI order.
        palette = [
          "0=${ansi.black}"
          "1=${ansi.red}"
          "2=${ansi.green}"
          "3=${ansi.yellow}"
          "4=${ansi.blue}"
          "5=${ansi.magenta}"
          "6=${ansi.cyan}"
          "7=${ansi.white}"
          "8=${ansi.brightBlack}"
          "9=${ansi.brightRed}"
          "10=${ansi.brightGreen}"
          "11=${ansi.brightYellow}"
          "12=${ansi.brightBlue}"
          "13=${ansi.brightMagenta}"
          "14=${ansi.brightCyan}"
          "15=${ansi.brightWhite}"
        ];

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
