# Omalauncher with apps on Home, Nextcloud tasks on the left and Kvaesitso as a fallback.
# Use it: imports = [ ../../modules/android/apps/omalauncher/logos.nix ];
{ config, lib, pkgs, ... }:
let
  caldav = config.services.caldav or { };
  account = caldav.accounts.nextcloud or null;
  python = pkgs.python3;
  enabled = (caldav.enable or false) && account != null;
  credential = config.android.secrets.caldav-nextcloud.path or "/data/adb/nixup/secrets/caldav-nextcloud";
  packages = [ python.pkgs.aiohttp python.pkgs.cryptography ];
  command = name: "${python}/bin/python3 -I -B /etc/logos-tasks/${name}.py";
  # Use cached packages directly. A custom Python environment needs a build on the phone.
  bootstrap = ''
    import sys
    sys.path[:0] = ["/etc/logos-tasks"] + "${python.pkgs.makePythonPath packages}".split(":")
  '';
in
{
  imports = [ ./. ../kvaesitso ../linkstow ../rufin ];

  android.apps."de.mm20.launcher2.release".defaultFor = lib.mkForce [ ];
  android.apps."dev.omalauncher".permissions = lib.mkIf enabled {
    contacts = true;
    phone = true;
    callLogs = false;
    microphone = false;
  };

  programs.omalauncher.files = {
    "widgets/logos.owl" = builtins.readFile ./logos.owl;
    "widgets/logos-apps.owl" = builtins.readFile ./logos-apps.owl;
    "widgets/logos-search.owl" = builtins.readFile ./logos-search.owl;
    "home/layout.toml" = builtins.readFile ./layout.toml;
    # Merge only the page and swipe-up settings into the launcher's style.
    "style/style.toml" = builtins.readFile ./style.toml;
  };

  environment = lib.mkIf enabled {
    systemPackages = [ python ] ++ packages;
    shellAliases.logos-tasks = command "shell";
    shellAliases.logos-home-restore = "${command "home"} restore";
    etc = {
      "logos-tasks/account.json".text = builtins.toJSON {
        inherit (account) url userName;
        # Nixup materializes the account's passwordFile as this runtime secret.
        passwordFile = credential;
      };
      "logos-tasks/nextcloud_api.py".text = builtins.readFile ../../../server/nextcloud/nextcloud_api.py;
      "logos-tasks/bridge.py".text = bootstrap + builtins.readFile ./bridge.py;
      "logos-tasks/pairing.py".text = builtins.readFile ./pairing.py;
      "logos-tasks/calls.py".text = bootstrap + builtins.readFile ./calls.py;
      "logos-tasks/dial.py".text = builtins.readFile ./dial.py;
      "logos-tasks/home.py".text = builtins.readFile ./home.py;
      "logos-tasks/tasks.py".text = builtins.readFile ./tasks.py;
      "logos-tasks/shell.py".text = bootstrap + builtins.readFile ./shell.py;
    };
  };

  systemd.services = lib.mkIf enabled {
    logos-tasks = {
      description = "Nextcloud tasks for Omalauncher";
      wantedBy = [ "multi-user.target" ];
      after = [ "tailnet-routes.service" ];
      restartTriggers = map (name: pkgs.writeText name config.environment.etc."logos-tasks/${name}".text)
        [ "bridge.py" "pairing.py" "tasks.py" "nextcloud_api.py" "account.json" ];
      serviceConfig = {
        DynamicUser = true;
        StateDirectory = "logos-tasks";
        LoadCredential = "caldav:${credential}";
        UMask = "0077";
        ExecStart = command "bridge";
        Restart = "on-failure";
        RestartSec = 15;
      };
    };

    logos-calls = {
      description = "Paired Home contact selection";
      wantedBy = [ "multi-user.target" ];
      restartTriggers = map (name: pkgs.writeText name config.environment.etc."logos-tasks/${name}".text)
        [ "calls.py" "pairing.py" "dial.py" ];
      serviceConfig = {
        DynamicUser = true;
        StateDirectory = "logos-calls";
        UMask = "0077";
        ExecStart = command "calls";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    # Only the local socket worker needs Android's Contacts database and cmd.
    logos-dial = {
      description = "Verify the saved contact and request a direct Android call";
      wantedBy = [ "multi-user.target" ];
      after = [ "logos-calls.service" ];
      restartTriggers = [ (pkgs.writeText "logos-dial.py" (builtins.readFile ./dial.py)) ];
      serviceConfig = {
        ExecStart = command "dial";
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

    logos-home = {
      description = "Install the Logos Home and Tasks pages after unlock";
      wantedBy = [ "multi-user.target" ];
      after = [ "logos-tasks.service" "logos-calls.service" ];
      restartTriggers = [
        (pkgs.writeText "logos-home.py" (builtins.readFile ./home.py))
        (pkgs.writeText "logos-home.json" (builtins.toJSON config.programs.omalauncher.files))
      ];
      serviceConfig = {
        # Waiting for the first unlock must not hold up activation.
        Type = "simple";
        RemainAfterExit = true;
        ExecStart = command "home";
      };
    };
  };
}
