# Square corners, no gaps or borders, and short window animations.
{ ... }:
{
  wayland.windowManager.niri.settings = {
    layout = {
      gaps = 0;
      border.off = { };
      focus-ring.off = { };
    };
    animations = {
      workspace-switch.duration-ms = 200;
      window-open.duration-ms = 200;
      window-close.duration-ms = 200;
    };
  };
}
