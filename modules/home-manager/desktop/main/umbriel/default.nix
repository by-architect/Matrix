# Umbriel 1.1 shares the desktop's apps and host settings. Keep Hyprland's
# dwindle layout, horizontal workspace gestures and J/K workspace shortcuts.
{ config, lib, options, pkgs, pkgs-unstable, ... }@args:
let
  cfg = config.programs.desktop;
  package = args.osConfig.programs.umbriel.package or pkgs-unstable.umbriel;
  inherit (import ../session.nix { inherit config lib options; }) autostart browser floatingApps;
  commands = import ../commands.nix { inherit config pkgs lib; };
  outputs = pkgs.writeShellApplication {
    name = "umbriel-outputs";
    runtimeInputs = [ package pkgs.jq ];
    text = ''
      SCALES=${lib.escapeShellArg (builtins.toJSON cfg.monitors)}
      ${builtins.readFile ./outputs.sh}
    '';
  };
  numbers = lib.range 1 10;
  workspace = i: let name = toString i; in
    { inherit name; order = i; }
    // lib.optionalAttrs (cfg.workspaces ? ${name}) {
      home_output = cfg.workspaces.${name};
    };
  output = name: scale: {
    inherit scale;
    workspace_axis = "horizontal";
    workspaces = "global";
  } // lib.optionalAttrs (name == cfg.primaryMonitor) {
    position = [ 0 0 ];
    focus_at_startup = true;
  };

  once = action: { inherit action; repeat = false; };
  workspaceKeys = i: let key = if i == 10 then "0" else toString i; in {
    "Mod+${key}" = once "workspace-switch ${toString i}";
    "Mod+Shift+${key}" = once "window-move-to-workspace ${toString i}";
  };
  settings = {
    general.autostart = [ (lib.getExe outputs) ] ++ autostart
      ++ lib.optional (browser != null) "sleep 6 && ${browser.command}";
    output = lib.mapAttrs output (removeAttrs cfg.monitors [ "*" ]);
    workspace = map workspace numbers;

    layout = { mode = "dwindle"; gap = 0; };
    appearance = { border_width = 0; corner_radius = 0; };
    animation = {
      duration_ms = 200;
      windows_in.style = "popin";
      windows_out.style = "popin";
      workspaces.style = "slide";
    };
    input = {
      keyboard = { layout = "tr"; options = "caps:escape"; };
      cursor = { theme = "Bibata-Modern-Ice"; size = 24; };
      focus.follows_mouse = "sloppy";
      touchpad = {
        enabled = true;
        natural_scroll = true;
        gestures.four_finger = { left = "workspaces"; right = "workspaces"; };
      };
      device = [ { name = "EPIC MOUSE V1"; sensitivity = -0.5; } ];
    };

    window_rule = [
      {
        match.app_id = map (app: "^${lib.escapeRegex app}$") floatingApps;
        default_floating = true;
      }
      { match.app_id = "^matrix[.]path-picker$"; default_fullscreen = true; }
    ] ++ lib.optional (browser != null) {
      match = { app_id = browser.appId; at_startup = true; };
      default_workspace = "10";
      default_focused = false;
    };

    keybinds = lib.mapAttrs (_: binding: {
      action = "spawn ${binding.command}";
      inherit (binding) repeat;
    }) commands // lib.mergeAttrsList (map workspaceKeys numbers) // {
      "Mod+Q" = once "window-close";
      "Mod+F" = once "window-toggle-fullscreen";
      # Umbriel has no pseudo-tiling. Tabs work in master and scrolling layouts.
      "Mod+H" = once "window-toggle-floating";
      "Mod+G" = once "column-toggle-tabbed";
      "Alt+Tab" = "window-focus-next";
      "Ctrl+Alt+Delete" = once "session-quit skip-confirmation";
      "Ctrl+Alt+Shift+Delete" = once "spawn poweroff";
      "Mod+Delete" = once "spawn systemctl hibernate";
      "Mod+Ctrl+K" = "workspace-next";
      "Mod+Ctrl+J" = "workspace-previous";
      "Mod+Ctrl+Shift+K" = "window-move-to-workspace-next";
      "Mod+Ctrl+Shift+J" = "window-move-to-workspace-previous";
      "XF86TouchpadToggle" = once (
        ''spawn if [ "$(umbriel config get input.touchpad.enabled)" = true ]; ''
        + "then umbriel config set input.touchpad.enabled false; "
        + "else umbriel config set input.touchpad.enabled true; fi"
      );
    };
  };
in
{
  xdg.configFile."umbriel/config.toml".source = (pkgs.formats.toml { }).generate "umbriel.toml" settings;
}
