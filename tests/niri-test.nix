# Check the desktop without a running session or the host's private settings.
# pmc limited nix build --no-link --impure --file tests/niri-test.nix
let
  inputs = (builtins.getFlake (toString ../.)).inputs;
  system = builtins.currentSystem;
  pkgs = inputs.nixpkgs.legacyPackages.${system};
  pkgs-unstable = inputs.nixpkgs-unstable.legacyPackages.${system};
  inherit (pkgs) lib;
  desktopSystem = ssh: (inputs.nixpkgs.lib.nixosSystem {
    inherit system;
    specialArgs = { inherit pkgs-unstable; };
    modules = [
      ../modules/system/apps/desktop
      ../modules/system/apps/display-manager/autologin.nix
      {
        boot.loader.systemd-boot.enable = true;
        fileSystems."/" = { device = "/dev/disk/by-label/sample"; fsType = "ext4"; };
        programs.autologin.user = "sample";
        programs.ssh = ssh;
        system.stateVersion = "25.05";
      }
    ];
  }).config;
  machine = desktopSystem { startAgent = true; };
  home = inputs.home-manager.lib.homeManagerConfiguration {
    inherit pkgs;
    extraSpecialArgs = {
      inherit inputs system pkgs-unstable;
      osConfig = machine;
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
  umbriel = files."umbriel/config.toml".source;
  settings = umbriel.value;
  desktop = home.config.wayland.windowManager.niri.extraConfig;
  bound = keys: command: lib.any (line:
    lib.hasPrefix "${keys} " (lib.trim line) && lib.hasInfix command line
  ) (lib.splitString "\n" desktop);
  session = "${machine.programs.hyprland.package}/bin/start-hyprland";
  hyprland = files."hypr/hyprland.lua".text;
  interrupt = lib.getExe (pkgs.callPackage ../modules/home-manager/desktop/main/emergency-interrupt.nix { });
  workerRule = lib.findFirst (rule: lib.any (c: lib.isAttrs c &&
    lib.hasSuffix "/bin/interrupt-nix-worker" c.command) rule.commands) null machine.security.sudo.extraRules;
in
assert workerRule.users == [ "sample" ];
assert lib.all (name: builtins.match "nixbld[0-9]+" name != null) (lib.splitString "," workerRule.runAs);
assert lib.hasInfix ''run("SUPER + Delete", "${interrupt} cpu")'' hyprland;
assert lib.hasInfix ''run("SUPER + SHIFT + Delete", "${interrupt} memory")'' hyprland;
assert !(lib.hasInfix ''run("SUPER + delete", "systemctl hibernate")'' hyprland);
assert bound "Mod+Delete" ''repeat=false { spawn-sh "${interrupt} cpu"'';
assert bound "Mod+Shift+Delete" ''repeat=false { spawn-sh "${interrupt} memory"'';
assert !(bound "Mod+Delete" "hibernate");
assert settings.keybinds."Mod+Delete" == { action = "spawn ${interrupt} cpu"; repeat = false; };
assert settings.keybinds."Mod+Shift+Delete" == { action = "spawn ${interrupt} memory"; repeat = false; };
assert bound "XF86Sleep" "systemctl hibernate";
assert machine.programs.ssh.startAgent && !machine.services.gnome.gcr-ssh-agent.enable;
assert machine.services.gnome.gnome-keyring.enable;
assert (desktopSystem { }).services.gnome.gcr-ssh-agent.enable;
assert lib.all (a: a.assertion) machine.assertions;
assert machine.programs.niri.enable && machine.programs.hyprland.enable;
assert machine.services.displayManager.defaultSession == "hyprland";
assert machine.xdg.portal.config.hyprland.default == "hyprland;gtk";
assert lib.hasInfix ''run("SUPER + T", "ghostty")'' hyprland;
assert lib.hasInfix ''hl.dsp.window.pseudo()'' hyprland;
assert lib.hasInfix ''hl.exec_cmd("qutebrowser"'' hyprland;
assert lib.hasInfix ''hyprland-session.target'' hyprland;
assert machine.programs.umbriel.enable && machine.programs.umbriel.package == pkgs-unstable.umbriel;
assert machine.programs.umbriel.portalPackage == pkgs-unstable.xdg-desktop-portal-umbriel;
assert lib.elem "umbriel" machine.services.displayManager.sessionData.sessionNames;
assert lib.hasInfix "--sessions " machine.services.greetd.settings.default_session.command;
assert machine.xdg.portal.config.umbriel.default == "umbriel;gtk";
assert machine.xdg.portal.config.umbriel."org.freedesktop.impl.portal.FileChooser" == "termfilechooser;gtk";
assert settings.layout.mode == "dwindle" && settings.layout.gap == 0;
assert settings.input.keyboard.layout == "tr" && settings.input.keyboard.options == "caps:escape";
assert settings.output.eDP-1.scale == 1.6 && settings.output.eDP-1.focus_at_startup;
assert (lib.last settings.workspace).home_output == "DP-2";
assert settings.keybinds."Mod+0".action == "workspace-switch 10";
assert settings.keybinds."Mod+Shift+0".action == "window-move-to-workspace 10";
assert settings.keybinds."Mod+Ctrl+J" == "workspace-previous";
assert settings.keybinds."Mod+Ctrl+K" == "workspace-next";
assert settings.keybinds."Mod+T".action == "spawn ghostty";
assert lib.hasInfix "volume --stream 3" settings.keybinds."Shift+XF86AudioRaiseVolume".action;
assert lib.hasInfix "player-volume down" settings.keybinds."Ctrl+XF86AudioLowerVolume".action;
assert lib.elem "sleep 6 && qutebrowser" settings.general.autostart;
assert (lib.last settings.window_rule).default_workspace == "10";
assert machine.services.greetd.settings.initial_session.command == session;
assert lib.hasSuffix "--cmd ${session}" machine.services.greetd.settings.default_session.command;
assert machine.xdg.portal.config.niri."org.freedesktop.impl.portal.FileChooser" == "termfilechooser;gtk";
assert files ? "niri/config.kdl" && !(files ? "hypr/hyprland.conf");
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
  nativeBuildInputs = [ pkgs.niri pkgs.jq pkgs-unstable.umbriel pkgs.hyprland ];
  inherit desktop umbriel hyprland;
  passAsFile = [ "desktop" "hyprland" ];
} ''
  export HOME="$TMPDIR/home" XDG_CONFIG_HOME="$TMPDIR/config" XDG_RUNTIME_DIR="$TMPDIR/run"
  mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$XDG_CONFIG_HOME"/{hypr,umbriel}
  ln -s "$hyprlandPath" "$XDG_CONFIG_HOME/hypr/hyprland.lua"
  Hyprland --verify-config
  niri validate --config "$desktopPath"
  ln -s "$umbriel" "$XDG_CONFIG_HOME/umbriel/config.toml"
  umbriel config validate
  bash ${./player-volume-test.sh} ${../modules/home-manager/desktop/main/niri/player-volume.sh}
  # Exercise the complete startup scripts, including the scale data supplied by Nix.
  bash ${./niri-outputs-test.sh} ${home.config.wayland.windowManager.niri.settings.spawn-at-startup}
  bash ${./umbriel-outputs-test.sh} ${builtins.head settings.general.autostart}
  touch "$out"
''
