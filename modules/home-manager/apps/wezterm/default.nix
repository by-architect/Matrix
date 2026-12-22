# wezterm — the WezTerm terminal.
#
# How it works:
#   1. Sets the font size, a simple tab bar, and the same colors as Ghostty.
#   2. Adds keys for splits, new tabs, and moving between panes and tabs.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/wezterm ];
{ config, lib, ... }:

let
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
    border = "#3a3d45";
    cursor = "#2a7a7a";
    fg = "#c6c6c6";
    fgDim = "#8a8d95";
    selectionBg = "#4a4d56";
    selectionFg = "#c6c6c6";
    surfaceAlt = "#33363e";
  };
in
{
  config = {
    programs.wezterm = {
      enable = true;

      settings = {
        font_size = 12;
        enable_tab_bar = true;

        use_fancy_tab_bar = false;
        show_tab_index_in_tab_bar = false;
        show_close_tab_button_in_tabs = false;
        show_new_tab_button_in_tab_bar = false;
        hide_tab_bar_if_only_one_tab = true;
        tab_bar_at_bottom = false;
        tab_max_width = 25;

        colors = {
          foreground = ui.fg;
          background = ui.bg;

          cursor_bg = ui.cursor;
          cursor_border = ui.cursor;
          cursor_fg = ui.bg;
          selection_fg = ui.selectionFg;
          selection_bg = ui.selectionBg;

          ansi = [
            ansi.black
            ansi.red
            ansi.green
            ansi.yellow
            ansi.blue
            ansi.magenta
            ansi.cyan
            ansi.white
          ];
          brights = [
            ansi.brightBlack
            ansi.brightRed
            ansi.brightGreen
            ansi.brightYellow
            ansi.brightBlue
            ansi.brightMagenta
            ansi.brightCyan
            ansi.brightWhite
          ];

          tab_bar = {
            background = ui.bg;

            active_tab = {
              bg_color = ui.border;
              fg_color = ansi.brightWhite;
              intensity = "Bold";
              underline = "None";
              italic = false;
              strikethrough = false;
            };

            inactive_tab = {
              bg_color = ui.bg;
              fg_color = ui.fgDim;
            };

            inactive_tab_hover = {
              bg_color = ui.surfaceAlt;
              fg_color = ui.fg;
              italic = false;
            };

            new_tab = {
              bg_color = ui.bg;
              fg_color = ui.fgDim;
            };

            new_tab_hover = {
              bg_color = ui.surfaceAlt;
              fg_color = ui.fg;
              italic = false;
            };
          };
        };
      };

      # Keys call wezterm.action.* functions, which plain Nix data cannot
      # express, so they stay as raw Lua.
      extraConfig = ''
        config.keys = {
          {
            key = 'o',
            mods = 'CTRL|SHIFT',
            action = wezterm.action.SplitHorizontal { domain = 'CurrentPaneDomain' },
          },
          {
            key = 'b',
            mods = 'CTRL|SHIFT',
            action = wezterm.action.SplitVertical { domain = 'CurrentPaneDomain' },
          },
          {
            key = 't',
            mods = 'SHIFT|ALT',
            action = wezterm.action.SpawnTab 'CurrentPaneDomain',
          },
          { key = 't', mods = 'SHIFT|CTRL', action = wezterm.action.SpawnTab 'DefaultDomain' },
          {
            key = 'k',
            mods = 'SHIFT|ALT',
            action = wezterm.action.ActivatePaneDirection 'Next',
          },
          {
            key = 'j',
            mods = 'SHIFT|ALT',
            action = wezterm.action.ActivatePaneDirection 'Prev',
          },
          {
            key = 'k',
            mods = 'CTRL|ALT',
            action = wezterm.action.ActivateTabRelative(1),
          },
          {
            key = 'j',
            mods = 'CTRL|ALT',
            action = wezterm.action.ActivateTabRelative(-1),
          },
        }
      '';
    };
  };
}
