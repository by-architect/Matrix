# desktop — Hyprland by default, with Niri and Umbriel available at login.
#
# How it works:
#   1. Installs the compositors and their screen sharing portals.
#      Pass pkgs-unstable in specialArgs for Umbriel 1.1 or newer on 26.11.
#   2. Registers the terminal file picker as the "open file" dialog, with
#      the GTK dialog as a fallback if the picker cannot start.
#   3. Turns on gvfs, which file managers use for trash and network places.
#   4. Its user half (settings, key binds, theme, tools) is
#      modules/home-manager/desktop/main, which the host imports in its user's
#      home-manager.users.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/desktop ];
#              the "open file" picker itself is the user's own import
#              (matrix/home/path-picker).
{ config, pkgs, lib, ... }@args:

let
  cfg = config.programs.desktop;
  # The 26.11 snapshot predates global workspace names and runtime overrides.
  packages = args.pkgs-unstable or pkgs;
  interruptUser = if cfg.nixInterruptUser != null then cfg.nixInterruptUser
    else config.programs.autologin.user or null;
  builders = map (i: "nixbld${toString i}") (lib.range 1 config.nix.nrBuildUsers);
  worker = pkgs.writeScriptBin "interrupt-nix-worker" ''
    #!${pkgs.python3}/bin/python3 -I
    ${builtins.readFile ./interrupt-nix-worker.py}
  '';
  allowWorker = interruptUser != null && config.nix.enable && builders != [ ];
in
{
  options.programs.desktop = {
    nixInterruptUser = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        User who can interrupt Nix build workers with the desktop shortcuts.
        By default this is the autologin user, if configured.
      '';
    };
    filePicker = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Use the terminal file picker for "open file" dialogs.

        The user half is the path picker, matrix/home/path-picker (a host imports it).
        Off leaves the plain GTK dialog.
      '';
    };
  };

  config = {
    # Only the fixed helper may run under a build account. Never grant
    # permission to run kill, a shell or the desktop selector as root.
    environment.systemPackages = lib.optional allowWorker worker;
    security.sudo.extraRules = lib.optional allowWorker {
      users = [ interruptUser ];
      runAs = lib.concatStringsSep "," builders;
      commands = [{
        command = "${worker}/bin/interrupt-nix-worker";
        options = [ "NOPASSWD" "NOSETENV" ];
      }];
    };

    programs.hyprland.enable = true;
    services.displayManager.defaultSession = "hyprland";
    programs.niri.enable = true;
    programs.umbriel = {
      enable = true;
      package = packages.umbriel;
      portalPackage = packages.xdg-desktop-portal-umbriel;
    };
    services.xserver.enable = true;
    services.gvfs.enable = true;

    # Niri enables GNOME Keyring. Keep it, but skip its SSH agent when
    # the host already starts the OpenSSH agent.
    services.gnome.gcr-ssh-agent.enable = lib.mkIf config.programs.ssh.startAgent (lib.mkDefault false);

    # A desktop-specific file replaces the portal package's whole routing table.
    xdg.portal = lib.mkIf cfg.filePicker {
      extraPortals = [ pkgs.xdg-desktop-portal-termfilechooser ];
      config.niri."org.freedesktop.impl.portal.FileChooser" = [ "termfilechooser" "gtk" ];
      config.hyprland = {
        default = [ "hyprland" "gtk" ];
        "org.freedesktop.impl.portal.FileChooser" = [ "termfilechooser" "gtk" ];
      };
      config.umbriel = {
        default = [ "umbriel" "gtk" ];
        "org.freedesktop.impl.portal.FileChooser" = [ "termfilechooser" "gtk" ];
      };
    };
  };
}
