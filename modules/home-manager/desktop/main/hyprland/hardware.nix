# hyprland/hardware — screens, keyboard layout, touchpad, mouse and laptop keys.
# The screen list and touchpad name come from programs.desktop.
{ config, lib, ... }:
let
  cfg = config.programs.desktop;
  scriptsDir = "${config.home.homeDirectory}/.config/hypr/scripts";
in
{
  config = {
    wayland.windowManager.hyprland.settings = {
      # Screens and their sizes: programs.desktop.monitors.
      monitor = cfg.monitors;

      # XWayland (X11) apps look soft at scale 1.6, because Hyprland stretches
      # them. force_zero_scaling stops that but makes every X11 app tiny, so it
      # stays off. Better fix: make the app run on Wayland (see apps/lmms).
      # xwayland.force_zero_scaling = true;

      workspace = cfg.workspaces;

      input = {
        kb_layout = "tr";
        kb_variant = "";
        kb_model = "";
        kb_options = "caps:escape";
        kb_rules = "";

        follow_mouse = 1;

        # -1.0 - 1.0, 0 means no modification.
        sensitivity = 0;

        touchpad = {
          natural_scroll = true;
        };
      };

      gesture = [
        "4, horizontal, workspace"
        "3, up, scale: 1.5, fullscreen"
      ];

      device = [
        {
          name = "epic-mouse-v1";
          sensitivity = -0.5;
        }
        {
          name = cfg.touchpadDevice;
          enabled = true;
        }
      ];

      binde = [
        # decrease/increase keyboard brightness
        ", xf86KbdBrightnessDown, exec, ${scriptsDir}/brightness-kbd.sh --dec"
        ", xf86KbdBrightnessUp, exec, ${scriptsDir}/brightness-kbd.sh --inc"
        # decrease/increase monitor brightness
        ", xf86MonBrightnessDown, exec, ${scriptsDir}/brightness.sh --dec"
        ", xf86MonBrightnessUp, exec, ${scriptsDir}/brightness.sh --inc"
      ];

      bind = [
        # ASUS Armory crate button
        ", xf86Launch1, exec, rog-control-center"
        # FN+F4 Switch keyboard RGB profile
        ", xf86Launch3, exec, asusctl led-mode -n"
        # FN+F5 change of fan profiles (Quite, Balance, Performance)
        ", xf86Launch4, exec, asusctl profile -n"
        # disable touchpad
        ", xf86TouchpadToggle, exec, ${scriptsDir}/touchpad.sh"
      ];
    };
  };
}
