# wifi — keeps the Wi-Fi networks this machine joins in the vault, and brings
# them back on a machine that has not got them.
#
# How it works:
#   1. `networks` are the networks to bring back. They are private (their
#      passwords), so a host reads them from the vault:
#        programs.wifi.networks = vault.json "matrix-system-wifi" "networks";
#      (the item matrix-system-wifi, its field networks: every network as JSON).
#   2. Whenever NetworkManager saves a Wi-Fi network, its name, security and
#      password are filed into that vault item (nx-vault set), as the main
#      user: the vault is fetched first, so a network another machine filed
#      meanwhile stays. A reinstall, or another machine, has the network from
#      there after its next rebuild. Off the tailnet the vault does not answer:
#      the import tries again every two minutes, and at every boot.
#   3. At each boot and rebuild, the networks in `networks` this machine has
#      no profile for are added. One it already has is left as it is.
#   4. Networks with a password (WPA/WPA2/WPA3 personal), and open ones. An
#      enterprise (802.1X) network, a hotspot this machine makes, and one
#      whose password only a desktop keyring holds are left out; a network
#      forgotten here stays in the vault (./wifi-script.nix).
#
# Warning: like every secret here, the passwords end up world-readable in
# /nix/store on every machine that imports this.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/network/wifi ];
#              (the vault filing needs nx-vault: matrix/system/nx-vault)
# Settings:    networks (from the vault) and user (the machine's main user), in the host file
{ config, pkgs, lib, hostName, ... }:
let
  cfg = config.programs.wifi;

  networksFile = pkgs.writeText "wifi-networks.json" (builtins.toJSON cfg.networks);
  script = import ./wifi-script.nix { inherit pkgs; };
  keyfiles = "/etc/NetworkManager/system-connections";
  # Filing needs the vault's own program, which the nx-vault module installs.
  canFile = config.programs ? nx-vault;
in
{
  options.programs.wifi = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        The user nx-vault runs as, to file the networks NetworkManager saves
        into the vault (2. above): the machine's main user, whose vault it is.
      '';
    };

    networks = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.anything);
      default = { };
      example = lib.literalExpression ''{ "Home" = { security = "wpa-psk"; psk = "…"; hidden = false; }; }'';
      description = ''
        The Wi-Fi networks to add where this machine has no profile for them,
        by name.

        Each: security (wpa-psk, sae, open, owe), psk, hidden, and from (the
        machine that first saved it). Private: a host reads them from the
        vault, vault.json "matrix-system-wifi" "networks".
      '';
    };

    vaultItem = lib.mkOption {
      type = lib.types.str;
      default = "matrix-system-wifi";
      description = ''
        The vault item the networks NetworkManager saves are filed into.

        Its field `networks` holds them all, as JSON.
      '';
    };
  };

  config = {
    # NetworkManager saves a profile by writing a new file and renaming it
    # over the old one, which changes the folder: a save is filed at once.
    systemd.paths.wifi-import = lib.mkIf canFile {
      description = "Watch NetworkManager's saved Wi-Fi networks";
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = keyfiles;
    };
    systemd.services.wifi-import = lib.mkIf canFile {
      description = "File saved Wi-Fi networks into the vault";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      # Off the tailnet, the vault does not answer: tried again, ten times at
      # most in an hour, then at the next save or boot.
      startLimitIntervalSec = 3600;
      startLimitBurst = 10;
      path = [ pkgs.util-linux ];   # runuser: nx-vault runs as the main user
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.python3}/bin/python3 ${script} import ${keyfiles} ${hostName} ${cfg.user} ${cfg.vaultItem} networks";
        Restart = "on-failure";
        RestartSec = "2min";
      };
    };

    # A new networksFile (the networks changed) restarts this with the rebuild.
    systemd.services.wifi-restore = {
      description = "Add the Wi-Fi networks in the vault this machine has not got";
      wantedBy = [ "multi-user.target" ];
      after = [ "NetworkManager.service" ];
      wants = [ "NetworkManager.service" ];
      path = [ config.networking.networkmanager.package ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.python3}/bin/python3 ${script} restore ${networksFile} ${keyfiles}";
      };
    };
  };
}
