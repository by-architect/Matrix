# wezterm — the WezTerm terminal.
#
# How it works:
#   1. Sets the font size, a simple tab bar, and the same colors as Ghostty.
#   2. Adds keys for splits, new tabs, and moving between panes and tabs.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/wezterm ];
{ config, lib, pkgs, ... }:

let
  palette = import ../../theme/palette.nix;
  inherit (palette) ui ansi;
  terminal = palette.terminalColors palette;
  themeDir = "${config.xdg.configHome}/matrix/theme";
in
{
  imports = [ ../../theme ];

  config = {
    programs.matrix-theme.templates."wezterm.json" = pkgs.writeText "wezterm-theme.json"
      (builtins.toJSON {
        fontSize = "@fontSize@";
        colors = {
          foreground = ui.fg;
          background = ui.bg;

          cursor_bg = ui.cursor;
          cursor_border = ui.cursor;
          cursor_fg = ui.bg;
          selection_fg = ui.selectionFg;
          selection_bg = ui.selectionBg;

          ansi = lib.take 8 terminal;
          brights = lib.drop 8 terminal;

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
      });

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
      };

      # Keys call wezterm.action.* functions, which plain Nix data cannot
      # express, so they stay as raw Lua.
      extraConfig = ''
        local theme_dir = ${builtins.toJSON themeDir}
        -- The parent sees each replacement of the current symlink.
        wezterm.add_to_config_reload_watch_list(theme_dir)
        local file = io.open(theme_dir .. "/current/wezterm.json", "r")
        if file then
          local theme = wezterm.json_parse(file:read("*a"))
          file:close()
          config.font_size = tonumber(theme.fontSize)
          config.colors = theme.colors
        end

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
