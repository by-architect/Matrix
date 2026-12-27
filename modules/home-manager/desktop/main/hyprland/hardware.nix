# hyprland/hardware — screens, keyboard layout, touchpad and mouse.
{ config, lib, ... }:
let
  cfg = config.programs.desktop;

  # Keep the host's monitor and workspace lines, but pass tables to Hyprland.
  fields = line: map lib.trim (lib.splitString "," line);
  monitorRule = line:
    let parts = fields line; in
    if builtins.length parts != 4 then
      throw "programs.desktop.monitors expects name,mode,position,scale in '${line}'"
    else
      builtins.listToAttrs (lib.zipListsWith lib.nameValuePair [ "output" "mode" "position" "scale" ] parts);

  workspaceRule = line:
    let
      parts = fields line;
      field = entry:
        let
          pair = builtins.match "([^:]+):(.+)" entry;
          value = lib.trim (builtins.elemAt pair 1);
        in
        if pair == null then throw "Expected a workspace option like 'monitor:DP-2' in '${line}'"
        else lib.nameValuePair (lib.trim (builtins.head pair))
          (if value == "true" then true else if value == "false" then false else value);
    in
    { workspace = builtins.head parts; } // builtins.listToAttrs (map field (builtins.tail parts));
in
{
  config.wayland.windowManager.hyprland.settings = {
    monitor = map monitorRule cfg.monitors;
    workspace_rule = map workspaceRule cfg.workspaces;

    # Keep XWayland scaling on. Disabling it makes X11 apps tiny at 1.6.
    config.input = {
      kb_layout = "tr";
      kb_variant = "";
      kb_model = "";
      kb_options = "caps:escape";
      kb_rules = "";
      follow_mouse = 1;
      sensitivity = 0;
      touchpad.natural_scroll = true;
    };

    gesture = [
      { fingers = 4; direction = "horizontal"; action = "workspace"; }
      { fingers = 3; direction = "up"; scale = 1.5; action = "fullscreen"; }
    ];

    device = [
      { name = "epic-mouse-v1"; sensitivity = -0.5; }
      { name = cfg.touchpadDevice; enabled = true; }
    ];
  };
}
