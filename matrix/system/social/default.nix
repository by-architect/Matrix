# social — supply the reply tracker with existing Matrix accounts.
# Use it: imports = [ …/matrix/system/social ];
# The host configures the Nextcloud and Synapse tools and Postmoogle.
{ config, lib, pkgs, ... }:
let
  synapse = config.services.synapse;
  folder = "matrix-social-accounts";
  vault = "/run/matrix-vault/vault.json";
in
{
  imports = [
    ../../../modules/server/social
    ../../../modules/server/nextcloud
    ../../../modules/server/synapse/postmoogle.nix
  ];

  services.social.accountsFile = "/var/lib/${folder}/accounts.json";
  systemd.services.matrix-server-social = {
    requires = [ "matrix-social-accounts.service" ];
    after = [ "matrix-social-accounts.service" "matrix-server-agent-tools.service" ];
  };

  # The vault copy is in memory and goes away at reboot. Refresh only the
  # fields needed here, as the vault owner. Keep the last good copy on disk
  # for starts before the next vault pull. Never pass the vault to the worker.
  systemd.paths.matrix-social-accounts = {
    wantedBy = [ "multi-user.target" ];
    pathConfig.PathChanged = vault;
  };
  systemd.services.matrix-social-accounts = {
    description = "Prepare private accounts for Nextcloud reply tasks";
    serviceConfig = {
      Type = "oneshot";
      User = synapse.user;
      StateDirectory = folder;
      StateDirectoryMode = "0700";
      UMask = "0077";
      ProtectHome = true;
      ProtectSystem = "strict";
      PrivateNetwork = true;
    };
    script = ''
      set -eu
      dest="$STATE_DIRECTORY/accounts.json"
      if test -r ${vault}; then
        ${lib.getExe pkgs.jq} -e \
          --arg host ${lib.escapeShellArg config.networking.hostName} \
          --arg port ${toString config.services.nextcloud.port} \
          --arg matrixPort ${toString synapse.port} \
          --arg bot ${lib.escapeShellArg synapse.bridges.postmoogle.login} \
          -f ${./accounts.jq} ${vault} > "$dest.new" 2>/dev/null || {
            echo "Check the reply tracker's accounts in the Matrix vault." >&2
            exit 1
          }
        if ${pkgs.diffutils}/bin/cmp -s "$dest.new" "$dest"; then
          rm -f "$dest.new"
        else
          mv -f "$dest.new" "$dest"
        fi
      fi
      test -s "$dest" || { echo "Run matrix vault pull on this host." >&2; exit 1; }
    '';
  };
}
