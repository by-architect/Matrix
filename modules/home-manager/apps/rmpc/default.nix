# rmpc — a music player in the terminal, for an MPD here or on another host.
#
# How it works:
#   1. Writes ~/.config/rmpc/config.ron (from config.nix) and its theme
#      (from theme.ron.nix).
#   2. `host` picks the machine that runs MPD, and `address` is its address
#      (the host file sets it from the vault). Empty means this machine.
#   3. Key binds are in config.nix (keybinds), with what each one does.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/rmpc ];
{ config, pkgs, lib, hostName, ... }:

let
  cfg = config.programs.rmpc;
  rmpcConfig = import ./config.nix;
  rmpcTheme = import ./theme.ron.nix;

  address =
    if cfg.host == "" then
      "127.0.0.1:${toString cfg.port}"
    else
      "${cfg.address}:${toString cfg.port}";
in
{
  imports = [ ../../theme ];

  options.programs.rmpc = {
    host = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "logos";
      description = ''
        The machine that runs MPD, by its name; its address is `address`.

        Empty (the default) means the MPD on this machine.
      '';
    };

    address = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "100.64.0.2";
      description = ''
        The address of `host`, the machine that runs MPD: its Tailscale
        address. Set it in the host file (from the vault); unused while `host`
        is empty.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 6600;
      description = "Port the MPD listens on.";
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.host == "" || cfg.address != "";
        message = "programs.rmpc.host = \"${cfg.host}\" needs programs.rmpc.address, that machine's address (set it from the vault).";
      }
    ];

    home.packages = [ pkgs.rmpc ];

    xdg.configFile."rmpc/config.ron".text = rmpcConfig { inherit address lib; };
    programs.matrix-theme.templates."rmpc.ron" = pkgs.writeText "rmpc-theme.ron" (rmpcTheme { inherit lib; });
    xdg.configFile."rmpc/themes/main.ron".source =
      config.lib.file.mkOutOfStoreSymlink "${config.xdg.configHome}/matrix/theme/current/rmpc.ron";
  };
}
