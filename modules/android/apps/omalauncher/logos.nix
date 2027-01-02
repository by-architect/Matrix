# Omalauncher with Matrix, Nextcloud, Apps and Search pages.
# Use it: imports = [ ../../modules/android/apps/omalauncher/logos.nix ];
{ config, lib, pkgs, ... }:
let
  caldav = config.services.caldav or { };
  account = caldav.accounts.nextcloud or null;
  python = pkgs.python3;
  enabled = (caldav.enable or false) && account != null;
  # Only the phone's outgoing trusted links. Never serialize a network record
  # wholesale. It also carries the vault's private key material.
  network = if config ? matrix.machine && config ? networking.hostName then
    (import ../../../../matrix/helpers/network-helper.nix { }).forHost config.networking.hostName
    else { self = { }; reachable = { }; };
  user = network.self.user or "";
  peers = lib.mapAttrs (name: peer: {
    inherit (peer) user system description sshPort ip;
    trusted = network.hostKeys.${name} != [ ];
  }) network.reachable;
  changes = names: map (name: pkgs.writeText name config.environment.etc."logos-tasks/${name}".text) names;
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

  options.programs.omalauncher.homeLocation = lib.mkOption {
    type = lib.types.submodule {
      options = {
        name = lib.mkOption {
          type = lib.types.nonEmptyStr;
          default = "Istanbul";
          description = "City label on Home.";
        };
        latitude = lib.mkOption {
          type = lib.types.numbers.between (-90) 90;
          default = 41.01;
          description = "City latitude in degrees.";
        };
        longitude = lib.mkOption {
          type = lib.types.numbers.between (-180) 180;
          default = 28.98;
          description = "City longitude in degrees.";
        };
        timeZone = lib.mkOption {
          type = lib.types.nonEmptyStr;
          default = "Europe/Istanbul";
          description = "IANA time zone for both cards.";
        };
      };
    };
    default = { };
    description = ''
      City for Home weather and prayer times. Use public city coordinates.
      They go into the system profile and to Open-Meteo and AlAdhan.
    '';
  };

  options.programs.omalauncher.homeCards = lib.mkOption {
    type = lib.types.listOf lib.types.lines;
    default = [ ];
    example = [ ''Text { text: "Notes"; style: title }'' ];
    description = ''
      Extra OWL nodes below the media player on the scrollable Home page.
      Each entry goes inside the same Column, in order. Use trusted OWL
      snippets with no face wrapper, top-level declarations or secrets.
    '';
  };

  config = {
    android.apps."de.mm20.launcher2.release".defaultFor = lib.mkForce [ ];
    android.apps."dev.omalauncher".permissions = lib.mkIf enabled {
      contacts = true;
      phone = true;
      callLogs = false;
      microphone = false;
    };

    programs.omalauncher.files = {
      "widgets/logos.owl" = builtins.readFile ./logos.owl;
      "widgets/logos-apps.owl" = lib.replaceStrings [ "    // @HOME_CARDS@" ]
        [ (lib.concatStringsSep "\n" config.programs.omalauncher.homeCards) ] (builtins.readFile ./logos-apps.owl);
      "widgets/logos-search.owl" = builtins.readFile ./logos-search.owl;
      "widgets/logos-entry.owl" = builtins.readFile ./logos-entry.owl;
      "widgets/logos-matrix.owl" = builtins.readFile ./logos-matrix.owl;
      "home/layout.toml" = builtins.readFile ./layout.toml;
      # Merge only the managed page and vertical swipe settings.
      "style/style.toml" = builtins.readFile ./style.toml;
    };

    environment = lib.mkIf enabled {
      systemPackages = [ python pkgs.openssh pkgs.tzdata ] ++ packages;
      shellAliases.logos-tasks = command "shell";
      shellAliases.logos-home-restore = "${command "home"} restore";
      shellAliases.logos-connect = command "launch";
      interactiveShellInit = lib.optionalString (peers != { }) ''
        if [ -t 0 ] && [ -z "''${SSH_CONNECTION:-}" ]; then
          ${command "launch"} --auto
        fi
      '';
      etc = {
        "logos-tasks/account.json".text = builtins.toJSON {
          inherit (account) url userName;
          zones = "${pkgs.tzdata}/share/zoneinfo";
          # Nixup materializes the account's passwordFile as this runtime secret.
          passwordFile = credential;
        };
        "logos-tasks/nextcloud_api.py".text = builtins.readFile ../../../server/nextcloud/nextcloud_api.py;
        "logos-tasks/bridge.py".text = bootstrap + builtins.readFile ./bridge.py;
        "logos-tasks/agenda.py".text = builtins.readFile ./agenda.py;
        "logos-tasks/peers.json".text = builtins.toJSON {
          inherit user peers;
          ssh = "${pkgs.openssh}/bin/ssh";
          key = if peers == { } then "" else "${config.users.users.${user}.home}/.ssh/id_rsa";
        };
        "logos-tasks/known_hosts".text = "# Trusted Matrix peers\n" + lib.concatMapStrings
          (name: lib.concatMapStrings (key: "${name} ${key}\n") network.hostKeys.${name}) (lib.attrNames peers);
        "logos-tasks/hub.py".text = bootstrap + builtins.readFile ./hub.py;
        "logos-tasks/today.py".text = builtins.readFile ./today.py;
        "logos-tasks/today.json".text = builtins.toJSON {
          location = config.programs.omalauncher.homeLocation;
          zones = "${pkgs.tzdata}/share/zoneinfo";
        };
        "logos-tasks/catalog.py".text = builtins.readFile ./catalog.py;
        "logos-tasks/local.py".text = builtins.readFile ./local.py;
        "logos-tasks/control.py".text = bootstrap + builtins.readFile ./control.py;
        "logos-tasks/fleet.py".text = bootstrap + builtins.readFile ./fleet.py;
        "logos-tasks/launch.py".text = bootstrap + builtins.readFile ./launch.py;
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
        restartTriggers = changes [ "bridge.py" "agenda.py" "pairing.py" "tasks.py" "nextcloud_api.py" "account.json" ];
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

      logos-hub = {
        description = "Paired launcher requests, weather, prayer times and app search";
        wantedBy = [ "multi-user.target" ];
        restartTriggers = changes [ "hub.py" "today.py" "today.json" "catalog.py" "pairing.py" "local.py" "dial.py" "peers.json" ];
        serviceConfig = {
          DynamicUser = true;
          StateDirectory = "logos-hub";
          UMask = "0077";
          ExecStart = command "hub";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      logos-fleet = lib.mkIf (peers != { }) {
        description = "Matrix Monitor over the phone user's existing SSH links";
        wantedBy = [ "multi-user.target" ];
        after = [ "tailnet-routes.service" ];
        restartTriggers = changes [ "fleet.py" "local.py" "dial.py" "peers.json" "known_hosts" ];
        serviceConfig = {
          User = user;
          UMask = "0077";
          ExecStart = command "fleet";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      logos-control = {
        description = "Check launcher actions and control Android media and Home shortcuts";
        wantedBy = [ "multi-user.target" ];
        after = [ "logos-hub.service" ];
        restartTriggers = changes [ "control.py" "local.py" "dial.py" "launch.py" "fleet.py" "peers.json" ];
        serviceConfig = {
          StateDirectory = "logos-control";
          StateDirectoryMode = "0700";
          UMask = "0077";
          ExecStart = command "control";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };

      logos-home = {
        description = "Install the Logos Home pages after unlock";
        wantedBy = [ "multi-user.target" ];
        after = [ "logos-tasks.service" "logos-calls.service" "logos-hub.service" ];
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
  };
}
