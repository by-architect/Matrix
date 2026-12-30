# Check the desktop without a running session or the host's private settings.
# pmc limited nix build --no-link --impure --file tests/niri-test.nix
let
  inputs = (builtins.getFlake (toString ../.)).inputs;
  system = builtins.currentSystem;
  pkgs = inputs.nixpkgs.legacyPackages.${system};
  inherit (pkgs) lib;
  machine = (inputs.nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      ../modules/system/apps/desktop
      ../modules/system/apps/display-manager/autologin.nix
      { programs.autologin.user = "sample"; system.stateVersion = "25.05"; }
    ];
  }).config;
  home = inputs.home-manager.lib.homeManagerConfiguration {
    inherit pkgs;
    extraSpecialArgs = {
      inherit inputs system;
      pkgs-unstable = pkgs;
      osConfig = { };
    };
    modules = [
      ../modules/home-manager/desktop/main
      ../modules/home-manager/desktop/dank-material-shell
      ../matrix/home/path-picker
      { options.programs.qutebrowser.defaultBrowser = lib.mkOption { type = lib.types.bool; default = true; }; }
      {
        programs.desktop.monitors = { "eDP-1" = 1.6; "DP-2" = 1; "*" = 1.6; };
        programs.desktop.primaryMonitor = "eDP-1";
        programs.desktop.workspaces."10" = "DP-2";
        home.stateVersion = "25.05";
        home.username = "sample";
        home.homeDirectory = "/home/sample";
        home.packages = lib.mkForce [ ];
        programs.desktop.phone = {
          user = "sample";
          address = "phone.example.invalid";
          sshPort = 2222;
        };
      }
    ];
  };
  files = home.config.xdg.configFile;
  desktop = home.config.wayland.windowManager.niri.extraConfig;
  bound = keys: command: lib.any (line:
    lib.hasPrefix "${keys} " (lib.trim line) && lib.hasInfix command line
  ) (lib.splitString "\n" desktop);
  session = "${pkgs.niri}/bin/niri-session";
in
assert machine.programs.niri.enable && !machine.programs.hyprland.enable;
assert machine.services.greetd.settings.initial_session.command == session;
assert lib.hasSuffix "--cmd ${session}" machine.services.greetd.settings.default_session.command;
assert machine.xdg.portal.config.niri."org.freedesktop.impl.portal.FileChooser" == "termfilechooser;gtk";
assert files ? "niri/config.kdl" && !(files ? "hypr/hyprland.lua") && !(files ? "hypr/hyprland.conf");
assert home.config.wayland.windowManager.niri.package == pkgs.niri;
assert home.config.services.swayidle.enable;
assert lib.hasInfix "dms ipc call lock lock" home.config.services.swayidle.events.before-sleep;
assert home.config.systemd.user.services.dms.Install.WantedBy == [ "graphical-session.target" ];
assert map (t: t.timeout) home.config.services.swayidle.timeouts == [ 50 60 ];
assert lib.hasInfix "sleep 6 && qutebrowser" desktop;
assert lib.hasInfix ''open-on-workspace "10"'' desktop;
assert lib.hasInfix ''open-on-output "DP-2"'' desktop;
assert lib.hasInfix "matrix[.]path-picker" desktop;
assert home.config.home.sessionVariables.GTK_USE_PORTAL == "1";
assert bound "Mod+Ctrl+J" "focus-column-right";
assert bound "Mod+Ctrl+K" "focus-column-left";
assert bound "Mod+Ctrl+H" "focus-workspace-up";
assert bound "Mod+Ctrl+L" "focus-workspace-down";
assert bound "Mod+Ctrl+Shift+J" "move-column-right";
assert bound "Mod+Ctrl+Shift+K" "move-column-left";
assert bound "Mod+Ctrl+Shift+H" "move-window-to-workspace-up";
assert bound "Mod+Ctrl+Shift+L" "move-window-to-workspace-down";
assert bound "Mod+0" ''focus-workspace "10"'';
assert bound "Mod+Shift+0" ''move-window-to-workspace "10"'';
assert bound "Mod+T" "ghostty";
assert bound "XF86AudioRaiseVolume" "wpctl set-volume -l 1.5 @DEFAULT_AUDIO_SINK@ 5%+";
assert bound "XF86AudioLowerVolume" "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-";
assert bound "Shift+XF86AudioRaiseVolume" "cmd media_session volume --stream 3 --adj raise";
assert bound "Shift+XF86AudioLowerVolume" "cmd media_session volume --stream 3 --adj lower";
assert bound "Shift+XF86AudioMute" "input keyevent 164";
assert bound "Ctrl+XF86AudioRaiseVolume" "/bin/player-volume up";
assert bound "Ctrl+XF86AudioLowerVolume" "/bin/player-volume down";
pkgs.runCommand "niri-config-test" {
  nativeBuildInputs = [ pkgs.niri pkgs.jq ];
  inherit desktop;
  passAsFile = [ "desktop" ];
} ''
  niri validate --config "$desktopPath"
  bash ${./player-volume-test.sh} ${../modules/home-manager/desktop/main/niri/player-volume.sh}
  bash ${./niri-outputs-test.sh} ${../modules/home-manager/desktop/main/niri/outputs.sh}
  touch "$out"
''
