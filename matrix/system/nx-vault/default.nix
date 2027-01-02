# nx-vault — the Bitwarden vault for the builds: fetched before each one, so the repository needs no secrets.
#
# How it works:
#   1. Installs `nx-vault` (vault-script.nix). Before every build it fetches each item of the vault into
#      /run/matrix-vault/vault.json, which modules and hosts read as vault.<item>.<field>
#      (matrix/helpers/vault.nix). matrix build, matrix update, install.sh and eval-hosts.sh run it first.
#   2. On a new machine, install.sh or matrix vault setup asks for the vault's address, the account's email and its
#      master password. Only the account's API key (it does not expire) and the key that opens its items are
#      kept, in /var/lib/matrix-vault/access.json; the master password is kept nowhere.
#   3. Makes those two folders, the main user's alone (0700): /var/lib/matrix-vault on the disk, and
#      /run/matrix-vault in memory, so the vault's copy never reaches the disk and is gone at reboot.
#   4. The vaults it reads, in order, are `servers` (/etc/matrix-vault/servers.json): Vaultwarden on `server`
#      (mjolnir), then bitwarden.com, which keeps a copy of it (modules/server/vaultwarden/bitwarden-sync.nix),
#      for when mjolnir is away and for a new machine that is not on the tailnet yet. A vault of the list with no
#      access here is set up by itself from its login item in the vault (vault-script.nix, 4).
#   5. `nx-vault renew` gives new values to items about to expire, the way their generate field says, and
#      `matrix health check-secrets` counts their expire dates down.
#   6. `nx-vault login` makes or changes a login from a JSON request on stdin (user, password, addresses,
#      one-time code secret, passkey), and `nx-vault check-password` checks the master password: what
#      qutebrowser's Bitwarden commands save, and how they check the person before a passkey signs in.
#   7. `matrix vault` (matrix-vault-script.nix; `matrix-vault` where there is no `matrix`) is how a person uses
#      it. Use matrix config for hosts, key for secrets and item for other notes. create-key uses the
#      installed makers and each vault item's generate field. Websites need a replacement from the user.
#
# Use it:      import it in a host: imports = [ …/matrix/system/nx-vault ];
#              every NixOS host file does, so every machine has it. Set up access with install.sh
#              or matrix vault setup before the first background build. In a module or host:
#              vault = import …/matrix/helpers/vault.nix { };   then vault.<item>.password
# See it:      matrix vault status, matrix vault list (names, kinds, field names, dates; never a secret),
#              matrix vault create-key list (the keys this machine can refresh)
{ config, pkgs, lib, ... }:
let
  cfg = config.programs.nx-vault;
  net = (import ../../helpers/network-helper.nix { }).forHost config.networking.hostName;

  python = pkgs.python3.withPackages (ps: [ ps.cryptography ps.argon2-cffi ]);
  program = pkgs.writeText "vault.py" (import ./vault-script.nix { });
  # NX_VAULT_TOOL: another copy of the program, the checkout's that is being built (matrix build and
  # eval-hosts.sh read it out of that checkout's vault-script.nix and pass it), so the copy is always in the
  # form that checkout's vault.nix reads.
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  # Share the vault reader and revision-checked writer, with a separate entry
  # point so the host editor isn't also a subcommand of matrix vault.
  configProgram = pkgs.writeText "matrix-config.py" (import ./vault-script.nix { hostConfig = true; });
  matrixConfig = printer.mkApp {
    name = "matrix-config";
    displayName = "matrix config";
    description = "Open the local vault copy and save edits to Vaultwarden for the next build.";
    usage = "matrix config <host> [main/host | main/matrix | module | --pick | --nvim]";
    help = [
      {
        section = "Commands";
        items = [
          { action = "<host>"; desc = "Open the combined host, user, machine and module JSONC in Vim"; }
          { action = "<host> --pick"; desc = "Choose main/host, main/matrix or any compatible module with fzf"; }
          { action = "<host> --nvim"; desc = "Enter opens a file. Press Backspace or - in Normal mode to see all configs again"; }
          { action = "<host> main/host"; desc = "Edit the trusted root Nix module. Migrated hosts require this module"; }
          { action = "<host> main/matrix"; desc = "Edit host, user and machine JSONC, including sync, Syncthing and logs"; }
          { action = "<host> <module>"; desc = "Edit one module by name or path, such as modules/home-manager/apps/glab"; }
        ];
      }
      {
        section = "Editing";
        items = [
          { action = "matrix vault pull"; desc = "Refresh the local copy before opening changes made on another machine"; }
          { action = "host enabled"; desc = "Set top-level enabled to false to exclude a host from Matrix. Rebuild active peers."; }
          { action = "module enabled"; desc = "Set false to stop importing the module and keep its options"; }
          { action = "options"; desc = "Preview missing defaults and removed options. Some modules only expose enabled."; }
          { action = "null"; desc = "Inherit from main/host or Nix. Temporary comments show available module defaults."; }
          { action = "-vault"; desc = "Use a key- item name or its vault ID. Never type a secret here."; }
          { action = "password-vault"; desc = "Use key-<host>-password or key-<host>-hashed-password for a hash"; }
          { action = "adbKey-vault"; desc = "Use key-<host>-adb with the public key from ~/.android/adbkey.pub in pub"; }
          { action = ":wqa"; desc = "In --nvim save all edits together. Use :w to add a new module with its defaults or :cq to cancel everything"; }
          { action = ":wq"; desc = "Save and quit. Use :q! to abandon unsaved changes."; }
          { action = "MATRIX_CONFIG_REPO"; desc = "Matrix checkout to scan, normally ~/Matrix"; }
        ];
      }
    ];
    runtimeInputs = [ pkgs.vim pkgs.neovim pkgs.nix pkgs.fzf ];
    text = ''
      if [ "$#" -eq 0 ] || help_wanted "$@"; then help_output; exit 0; fi
      export NIX_PATH="nixpkgs=${pkgs.path}"
      exec ${python}/bin/python3 -I ${configProgram} "$@"
    '';
  };

  # `matrix vault`: nx-vault's commands, and create-key with the makers below and the modules'.
  keyMakersJson = pkgs.writeText "matrix-vault-key-makers.json" (builtins.toJSON
    (lib.mapAttrs (_: maker: { inherit (maker) description; program = lib.getExe maker.program; }) cfg.keyMakers));
  matrixVault = printer.mkApp {
    name = "matrix-vault";
    displayName = "matrix vault";
    description = "Manage items and keys in Vaultwarden.";
    usage = "matrix vault <command>";
    help = [
      {
        section = "Keys";
        items = [
          { action = "create-key list"; desc = "Show installed makers and vault keys with their refresh methods"; }
          { action = "create-key <name>"; desc = "Refresh and save a key, waiting for hidden input for website keys"; }
          { action = "key list [name]"; desc = "List keys without revealing their values"; }
          { action = "key add <name>"; desc = "Enter a key or generate one with --generate hex:64"; }
          { action = "key edit <name>"; desc = "Replace a key or change only --generate or --expiry"; }
          { action = "key remove <name>"; desc = "Move a key to the trash after confirmation"; }
          { action = "renew [item…]"; desc = "Renew items by name (including names from key list) or review those expiring within 30 days"; }
        ];
      }
      {
        section = "Vault";
        items = [
          { action = "pull"; desc = "Refresh the local copy used by builds and lists"; }
          { action = "setup [server]"; desc = "Sign this machine in to a vault"; }
          { action = "status"; desc = "Check access and the local copy"; }
          { action = "list"; desc = "List all item names, fields and expiry dates without values"; }
          { action = "clipboard --json"; desc = "List cached login and card IDs, names and available fields"; }
          { action = "clipboard --copy ID FIELD"; desc = "Copy user, password, number, code or date to the Wayland clipboard"; }
          { action = "item list [name]"; desc = "List Matrix items by their current names"; }
          { action = "item add|edit <name> <field>"; desc = "Create a Matrix note or update one custom field"; }
          { action = "item remove <name>"; desc = "Move a Matrix item to the trash after confirmation"; }
          { action = "organize"; desc = "Preview Matrix item names on Vaultwarden and show the command to apply them"; }
          { action = "organize --apply <code>"; desc = "Apply and verify the reviewed changes"; }
        ];
      }
      {
        section = "Scripts";
        items = [
          { action = "set <item> <field>"; desc = "One field of an item, its value from stdin (an item not there is made)"; }
          { action = "login"; desc = "Make or change a login, from a JSON request on stdin"; }
          { action = "put"; desc = "Make or change whole items by name, from a JSON request on stdin"; }
          { action = "import-settings [--apply]"; desc = "Preview private settings from stdin or import missing notes on Vaultwarden"; }
          { action = "check-password"; desc = "Whether the master password on stdin is the account's"; }
        ];
      }
    ];
    runtimeInputs = [ pkgs.gawk pkgs.gnused pkgs.gnugrep pkgs.wl-clipboard ];
    preamble = ''
      NX_VAULT=${nxVault}/bin/nx-vault
      KEY_MAKERS_JSON=${keyMakersJson}
    '';
    text = import ./matrix-vault-script.nix { };
  };

  # The subscription token, from `claude setup-token` on this machine: its sign-in in the browser is the
  # whole of making it. A wide recording keeps the long token on one line, read out of it, never shown again.
  claudeMaker = pkgs.writeShellApplication {
    name = "matrix-vault-key-claude";
    runtimeInputs = [ pkgs.util-linux pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.jq ];
    text = ''
      if ! command -v claude >/dev/null 2>&1; then
        echo "Claude Code is not installed on this machine: make the key on one that has it and a browser." >&2
        exit 1
      fi
      log="$(mktemp -p "''${XDG_RUNTIME_DIR:-/tmp}" claude-setup-token.XXXXXX)"
      trap 'rm -f "$log"' EXIT
      echo "Sign in to Claude in the browser (claude setup-token); the token goes into the vault by itself." >/dev/tty
      script -q -e -c 'stty cols 1000 rows 50 2>/dev/null; exec claude setup-token' "$log" </dev/tty >/dev/tty 2>&1
      token="$(sed 's/\x1b\[[0-9;?]*[ -\/]*[@-~]//g' "$log" | grep -ao 'sk-ant-oat01-[A-Za-z0-9_-]\{40,\}' | tail -n 1 || true)"
      if [ -z "$token" ]; then
        echo "claude setup-token printed no token; nothing was saved." >&2
        exit 1
      fi
      jq -n --arg token "$token" --arg expiry "$(date -d '+365 days' +%Y-%m-%d)" '{items: [{
        name: "key-claude-oauth",
        fields: {key: $token, expiry: $expiry, generate: "matrix vault create-key claude"}
      }]}'
    '';
  };

  # A Duck Address token: qutebrowser's qute-duck signs in with the passphrase Duck emails, and puts the token
  # into the vault itself (nx-vault set), so nothing is left to store here.
  duckMaker = pkgs.writeShellApplication {
    name = "matrix-vault-key-duck";
    text = ''
      if ! command -v qute-duck >/dev/null 2>&1; then
        echo "qute-duck (modules/home-manager/apps/qutebrowser) is not installed on this machine." >&2
        exit 1
      fi
      qute-duck login </dev/tty >/dev/tty 2>&1
      echo '{"items": []}'
    '';
  };

  nxVault = pkgs.writeShellScriptBin "nx-vault" ''
    exec ${python}/bin/python3 -I "''${NX_VAULT_TOOL:-${program}}" "$@"
  '';

  # The server's Vaultwarden address on the tailnet: its own setting on the
  # server itself, the module's default (https://<machine>.<tailnet>.ts.net/vault)
  # everywhere else.
  serverUrl =
    if cfg.server == config.networking.hostName && config.services.vaultwarden ? url
    then config.services.vaultwarden.url
    else if net.hosts ? ${cfg.server} then "https://${net.hosts.${cfg.server}.dns}/vault"
    else null;
in
{
  imports = [ ./music.nix ];

  options.programs.nx-vault = {
    configCli = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = matrixConfig;
      description = "The matrix config host and module editor.";
    };

    keyMakers = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          description = lib.mkOption {
            type = lib.types.str;
            description = "What it makes, in one line (matrix vault create-key lists it).";
          };
          program = lib.mkOption {
            type = lib.types.package;
            description = ''
              Makes the key: does what making it takes, talking to the person on the terminal, then prints the
              vault request on stdout ({"items": [...]}, as `nx-vault put` takes it; empty when it stored the
              key itself). Its main program runs.
            '';
          };
        };
      });
      default = { };
      description = ''
        Keys `matrix vault create-key <name>` makes and puts into the vault by itself, by name.

        Modules add theirs (t3, fingerprint); claude and duck come with this one. A
        maker asks the person only what making the key itself takes (a sign-in); storing it asks
        nothing.
      '';
    };

    cli = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = matrixVault;
      defaultText = lib.literalExpression "matrix-vault";
      description = "The `matrix vault` program (the matrix command passes `vault` on to it).";
    };

    server = lib.mkOption {
      type = lib.types.str;
      default = "mjolnir";
      description = ''
        The machine whose Vaultwarden is the vault, by its name (hosts/<name>).

        Its address on the tailnet comes first in servers. nx-vault renew
        writes there.
      '';
    };

    servers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.optional (serverUrl != null && serverUrl != "") serverUrl ++ [ "https://vault.bitwarden.com" ];
      defaultText = lib.literalExpression ''[ "https://<server>.<tailnet>.ts.net/vault" "https://vault.bitwarden.com" ]'';
      example = [ "https://mjolnir.tail1234.ts.net/vault" "https://vault.bitwarden.eu" ];
      description = ''
        The vaults a build reads, in order: the first one that answers is used.

        Vaultwarden on the server, then bitwarden.com, which keeps a copy of
        it. A vault here with no access on this machine is set up by itself,
        from its login item in the vault: the item with its address, user
        and password (and its API key as the fields id and key, which
        bitwarden.com needs to skip its new-device code).
      '';
    };
  };

  config = {
    environment.systemPackages = [ nxVault matrixVault ];

    programs.nx-vault.keyMakers = {
      claude = {
        description = "The Claude subscription token (claude setup-token: a sign-in in the browser), CLIProxyAPI's login";
        program = claudeMaker;
      };
      duck = {
        description = "The Duck Address token (qute-duck login: the passphrase Duck emails)";
        program = duckMaker;
      };
    };

    environment.etc."matrix-vault/servers.json".text = builtins.toJSON { inherit (cfg) servers; };
    systemd.tmpfiles.rules = [
      "d /var/lib/matrix-vault 0700 ${net.self.user} users -"
      "d /run/matrix-vault 0700 ${net.self.user} users -"
    ];
  };
}
