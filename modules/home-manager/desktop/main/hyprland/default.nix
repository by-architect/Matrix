# Keep the Hyprland Lua session and its physical number-row bindings.
{ config, lib, options, pkgs, ... }:
let
  cfg = config.programs.desktop;
  inherit (import ../session.nix { inherit config lib options; }) autostart browser floatingApps;
  commands = import ../commands.nix { inherit config pkgs lib; };
  toLua = lib.generators.toLua { };
  bind = key: binding:
    let
      keys = lib.replaceStrings [ "Mod" "Ctrl" "Shift" "+" ] [ "SUPER" "CTRL" "SHIFT" " + " ] key;
      flags = lib.optionalString binding.repeat ", { repeating = true }";
    in
    "run(${toLua keys}, ${toLua binding.command}${flags})";
  monitor = name: scale: {
    output = if name == "*" then "" else name;
    mode = "highres";
    position = if name == cfg.primaryMonitor then "0x0" else "auto";
    scale = toString scale;
  };
in
{
  options.programs.desktop.touchpadDevice = lib.mkOption {
    type = lib.types.str;
    default = "asue1209:00-04f3:319f-touchpad";
    description = "Hyprland touchpad name from `hyprctl devices` for the touchpad key.";
  };

  config.wayland.windowManager.hyprland = {
    enable = true;
    configType = "lua";
    # NixOS installs the compositor. Home Manager imports the display before
    # it starts graphical-session.target for swayidle and the existing shell.
    package = null;
    portalPackage = null;
    systemd.enable = true;
    settings = {
      env = lib.mapAttrsToList (name: value: { _args = [ name value ]; }) {
        XCURSOR_SIZE = "24";
        HYPRCURSOR_SIZE = "24";
        HYPRCURSOR_THEME = "Bibata-Modern-Ice";
        QT_QUICK_CONTROLS_STYLE = "org.hyprland.style";
      };
      monitor = lib.mapAttrsToList monitor (removeAttrs cfg.monitors [ "*" ])
        ++ lib.optional (cfg.monitors ? "*") (monitor "*" cfg.monitors."*");
      workspace_rule = lib.mapAttrsToList (workspace: monitor: {
        inherit workspace monitor;
        default = true;
      }) cfg.workspaces;
      window_rule = map (app: {
        match.class = "^(${lib.escapeRegex app})$";
        float = true;
      }) floatingApps ++ [
        { match.class = "^matrix[.]path-picker$"; fullscreen = true; }
      ];
      config = {
        general = { border_size = 0; gaps_in = 0; gaps_out = 0; };
        decoration.rounding = 0;
        misc = { disable_hyprland_logo = true; disable_splash_rendering = true; };
        input = {
          kb_layout = "tr";
          kb_options = "caps:escape";
          follow_mouse = 1;
          sensitivity = 0;
          touchpad.natural_scroll = true;
        };
      };
      animation = [
        { leaf = "workspaces"; enabled = true; speed = 2; bezier = "default"; }
        { leaf = "windows"; enabled = true; speed = 2; bezier = "default"; style = "popin"; }
      ];
      gesture = [
        { fingers = 4; direction = "horizontal"; action = "workspace"; }
        { fingers = 3; direction = "up"; scale = 1.5; action = "fullscreen"; }
      ];
      device = [
        { name = "epic-mouse-v1"; sensitivity = -0.5; }
        { name = cfg.touchpadDevice; enabled = true; }
      ];
    };
    extraConfig = ''
      hl.on("hyprland.start", function()
        ${lib.concatMapStringsSep "\n        " (command: "hl.exec_cmd(${toLua command})") autostart}
        ${lib.optionalString (browser != null) ''
          hl.timer(function()
            hl.exec_cmd("${browser.command}", { workspace = "10 silent" })
          end, { timeout = 6000, type = "oneshot" })
        ''}
      end)

      do
        local function run(keys, command, flags)
          hl.bind(keys, hl.dsp.exec_cmd(command), flags)
        end

        -- Windows
        hl.bind("SUPER + Q", hl.dsp.window.close())
        hl.bind("SUPER + H", hl.dsp.window.pseudo())
        hl.bind("SUPER + G", hl.dsp.group.toggle())
        hl.bind("SUPER + F", hl.dsp.window.fullscreen())
        hl.bind("ALT + tab", hl.dsp.window.cycle_next())
        hl.bind("ALT + tab", hl.dsp.window.bring_to_top())
        hl.bind("SUPER + mouse:272", hl.dsp.window.drag(), { mouse = true })
        hl.bind("SUPER + mouse:273", hl.dsp.window.resize(), { mouse = true })

        -- Session
        hl.bind("CTRL + ALT + delete", hl.dsp.exit())
        run("CTRL + ALT + SHIFT + delete", "poweroff")
        run("SUPER + delete", "systemctl hibernate")

        -- Workspaces
        hl.bind("SUPER + CTRL + K", hl.dsp.focus({ workspace = "e+1" }))
        hl.bind("SUPER + CTRL + J", hl.dsp.focus({ workspace = "e-1" }))
        hl.bind("SUPER + CTRL + SHIFT + J", hl.dsp.window.move({ workspace = "-1" }))
        hl.bind("SUPER + CTRL + SHIFT + K", hl.dsp.window.move({ workspace = "+1" }))

        -- Use the physical number row on any layout. Code 10 is 1, code 19 is 0.
        for i = 1, 10 do
          local key = "code:" .. (i + 9)
          hl.bind("SUPER + " .. key, hl.dsp.focus({ workspace = i }))
          hl.bind("SUPER + SHIFT + " .. key, hl.dsp.window.move({ workspace = i }))
        end

        ${lib.concatStringsSep "\n  " (lib.mapAttrsToList bind commands)}

        local touchpadEnabled = true
        hl.bind("XF86TouchpadToggle", function()
          touchpadEnabled = not touchpadEnabled
          hl.device({ name = ${toLua cfg.touchpadDevice}, enabled = touchpadEnabled })
        end)
      end
    '';
  };
}
