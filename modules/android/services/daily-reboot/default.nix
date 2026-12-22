# Nixup's calendar timers wait for the phone to wake up. Use a kernel wake
# alarm so a sleeping phone can restart at the configured local time.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.daily-reboot;
  program = pkgs.writeText "daily-reboot.py" (builtins.readFile ./daily_reboot.py);
in
{
  options.services.daily-reboot = {
    enable = lib.mkEnableOption "a daily Android restart";
    time = lib.mkOption {
      type = lib.types.strMatching "([01][0-9]|2[0-3]):[0-5][0-9]";
      default = "03:00";
      description = ''
        Daily restart time on the phone's 24-hour clock. Android may need
        the first unlock after a restart before apps can receive messages.
      '';
    };
  };

  config.systemd.services.daily-reboot = lib.mkIf cfg.enable {
    description = "Restart Android daily at ${cfg.time} local time";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 -I -u ${program} ${cfg.time}";
      StateDirectory = "daily-reboot";
      Restart = "on-failure";
      RestartSec = 60;
    };
  };
}
