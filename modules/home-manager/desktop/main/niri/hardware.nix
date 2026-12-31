# Niri numbers workspaces separately on each screen. Give them names so
# Super+0 still finds workspace 10 after plugging in the external display.
{ config, lib, pkgs, ... }:
let
  cfg = config.programs.desktop;
  outputs = pkgs.writeShellApplication {
    name = "niri-outputs";
    runtimeInputs = [ pkgs.niri pkgs.jq ];
    text = ''
      SCALES=${lib.escapeShellArg (builtins.toJSON cfg.monitors)}
      ${builtins.readFile ./outputs.sh}
    '';
  };
  output = name: scale: {
    output = {
      _args = [ name ];
      inherit scale;
    } // lib.optionalAttrs (name == cfg.primaryMonitor) {
      position._props = { x = 0; y = 0; };
      focus-at-startup = { };
    };
  };
  workspace = i: let name = toString i; in {
    workspace = { _args = [ name ]; }
      // lib.optionalAttrs (cfg.workspaces ? ${name}) {
        open-on-output = cfg.workspaces.${name};
      };
  };
in
{
  config.wayland.windowManager.niri.settings = {
    _children = lib.mapAttrsToList output (removeAttrs cfg.monitors [ "*" ]) ++ map workspace (lib.range 1 10);
    spawn-at-startup = lib.getExe outputs;
    input = {
      keyboard.xkb = { layout = "tr"; options = "caps:escape"; };
      focus-follows-mouse = { };
      disable-power-key-handling = { };
      touchpad.natural-scroll = { };
      mouse.accel-speed = -0.5;
    };
  };
}
