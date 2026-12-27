# hyprland/decoration — the look: no borders, gaps or rounded corners, and
# short window and workspace animations.
{ ... }:
{
  config = {
    wayland.windowManager.hyprland.settings = {
      config.general = {
        border_size = 0;
        gaps_out = 0;
        gaps_in = 0;
      };

      config.decoration.rounding = 0;

      animation = [
        { leaf = "workspaces"; enabled = true; speed = 2; bezier = "default"; }
        { leaf = "windows"; enabled = true; speed = 2; bezier = "default"; style = "popin"; }
      ];
    };
  };
}
