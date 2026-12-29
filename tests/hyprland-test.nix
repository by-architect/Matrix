# Check the desktop without a running session or the host's private settings.
# pmc limited nix build --no-link --impure --file tests/hyprland-test.nix
let
  inputs = (builtins.getFlake (toString ../.)).inputs;
  system = builtins.currentSystem;
  pkgs = inputs.nixpkgs.legacyPackages.${system};
  inherit (pkgs) lib;
  home = inputs.home-manager.lib.homeManagerConfiguration {
    inherit pkgs;
    extraSpecialArgs = {
      inherit inputs system;
      pkgs-unstable = pkgs;
      osConfig = { };
    };
    modules = [
      ../modules/home-manager/desktop/main
      ../matrix/home/path-picker
      { options.programs.qutebrowser.defaultBrowser = lib.mkOption { type = lib.types.bool; default = true; }; }
      {
        # This state version defaults to hyprland.conf unless explicitly overridden.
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
  desktop = files."hypr/hyprland.lua".text;
  bound = keys: command: lib.any (line:
    lib.hasInfix ''run("${keys}",'' line && lib.hasInfix command line
  ) (lib.splitString "\n" desktop);
in
assert !(files ? "hypr/hyprland.conf");
assert lib.hasInfix ''hl.on("hyprland.start"'' desktop;
assert lib.hasInfix ''hl.exec_cmd("qutebrowser"'' desktop;
assert lib.hasInfix ''hl.env("GTK_USE_PORTAL", "1")'' desktop;
assert lib.hasInfix "ghostty" desktop;
assert bound "XF86AudioRaiseVolume" "wpctl set-volume -l 1.5 @DEFAULT_AUDIO_SINK@ 5%+";
assert bound "XF86AudioLowerVolume" "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-";
assert bound "SHIFT + XF86AudioRaiseVolume" "cmd media_session volume --stream 3 --adj raise";
assert bound "SHIFT + XF86AudioLowerVolume" "cmd media_session volume --stream 3 --adj lower";
assert bound "SHIFT + XF86AudioMute" "input keyevent 164";
assert bound "CTRL + XF86AudioRaiseVolume" "/bin/player-volume up";
assert bound "CTRL + XF86AudioLowerVolume" "/bin/player-volume down";
pkgs.runCommand "hyprland-config-test" {
  nativeBuildInputs = [ pkgs.hyprland pkgs.jq ];
  inherit desktop;
  passAsFile = [ "desktop" ];
} ''
  export HOME="$TMPDIR/home" XDG_CONFIG_HOME="$TMPDIR/home/.config" XDG_RUNTIME_DIR="$TMPDIR/run"
  mkdir -p "$XDG_CONFIG_HOME/hypr" "$XDG_RUNTIME_DIR"
  ln -s "$desktopPath" "$XDG_CONFIG_HOME/hypr/hyprland.lua"
  Hyprland --verify-config
  bash ${./player-volume-test.sh} ${../modules/home-manager/desktop/main/hyprland/player-volume.sh}
  touch "$out"
''
