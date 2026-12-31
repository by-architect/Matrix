# The interactive machines and automated tests share desktop settings.
profile:
{ lib, pkgs, ... }:
let
  desktop = profile == "desktop";
  graphical = builtins.elem profile [ "desktop" "hyprland" "niri" ];
  launch = if profile == "niri" then "niri-session" else "start-hyprland";
in
lib.mkMerge [
  (lib.mkIf (profile == "server") {
    virtualisation.docker.enable = true;
    environment.systemPackages = with pkgs; [ postgresql redis sqlite ];
  })
  (lib.mkIf graphical {
    users.users.tester = {
      isNormalUser = true;
      uid = 1000;
      extraGroups = [ "video" "input" "render" ];
    };
    hardware.graphics.enable = true;
    environment.sessionVariables.LIBGL_ALWAYS_SOFTWARE = "1";
    environment.systemPackages = with pkgs; [ foot xterm ];
  })
  (lib.mkIf desktop {
    services.xserver = {
      enable = true;
      displayManager.lightdm.enable = true;
      desktopManager.xfce.enable = true;
    };
    services.displayManager.autoLogin = { enable = true; user = "tester"; };
  })
  (lib.mkIf (graphical && !desktop) {
    programs.niri.enable = profile == "niri";
    programs.hyprland.enable = profile == "hyprland";
    services.greetd.enable = true;
    services.greetd.settings.default_session = {
      user = "tester";
      command = "/run/current-system/sw/bin/${launch}";
    };
  })
]
