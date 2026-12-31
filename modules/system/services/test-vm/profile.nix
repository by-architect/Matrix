# The interactive machines and automated tests share desktop settings.
profile:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  desktop = profile == "desktop";
  graphical = builtins.elem profile [
    "desktop"
    "hyprland"
    "niri"
  ];
  launch = if profile == "niri" then "niri-session" else "start-hyprland";
  passwordTests = config.matrixTest.passwordTests;
in
{
  options.matrixTest.passwordTests = lib.mkEnableOption "password prompts in a desktop test with its own credentials";
  config = lib.mkMerge [
    (lib.mkIf (profile == "server") {
      virtualisation.docker.enable = true;
      environment.systemPackages = with pkgs; [
        postgresql
        redis
        sqlite
      ];
    })
    (lib.mkIf graphical {
      users.users.tester = {
        isNormalUser = true;
        uid = 1000;
        extraGroups = [
          "video"
          "input"
          "render"
        ];
      };
      hardware.graphics.enable = true;
      environment.sessionVariables.LIBGL_ALWAYS_SOFTWARE = "1";
      environment.systemPackages = with pkgs; [
        foot
        xterm
      ];
    })
    (lib.mkIf (graphical && !passwordTests) {
      # Only the test desktop account needs unattended administrative actions.
      # Keep password logins locked and SSH restricted to the reservation key.
      services.gnome.gnome-keyring.enable = false;
      security.sudo.extraRules = [
        {
          users = [ "tester" ];
          commands = [
            {
              command = "ALL";
              options = [ "NOPASSWD" ];
            }
          ];
        }
      ];
      security.polkit.extraConfig = ''
        polkit.addRule(function(action, subject) {
          if (subject.user === "tester" && subject.local && subject.active) {
            return polkit.Result.YES;
          }
        });
      '';
    })
    (lib.mkIf desktop {
      services.xserver = {
        enable = true;
        displayManager.lightdm.enable = true;
        desktopManager.xfce.enable = true;
        desktopManager.xfce.enableScreensaver = passwordTests;
      };
      services.displayManager.autoLogin = {
        enable = !passwordTests;
        user = "tester";
      };
    })
    (lib.mkIf (graphical && !desktop) {
      programs.niri.enable = profile == "niri";
      programs.hyprland.enable = profile == "hyprland";
      services.greetd.enable = true;
      services.greetd.settings.default_session = lib.mkIf (!passwordTests) {
        user = "tester";
        command = "/run/current-system/sw/bin/${launch}";
      };
    })
  ];
}
