# hyprland/decoration — the look: no borders, gaps or rounded corners, and
# short window and workspace animations.
{ config, lib, ... }:
{
  config = {
    wayland.windowManager.hyprland.settings = {
      general = {
        border_size = 0;
        gaps_out = 0;
        gaps_in = 0;
      };

      decoration = {
        rounding = 0;
      };

      animation = [
        "workspaces, 1, 2, default"
        "windows, 1, 2, default, popin"
      ];
    };
  };
}
