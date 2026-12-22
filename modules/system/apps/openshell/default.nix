# openshell — the openshell command, signed in to the home server's OpenShell gateway.
#
# How it works:
#   1. Installs `openshell`: NVIDIA's own build of the release the gateway
#      runs (package.nix; nixpkgs' is too old to talk to it).
#   2. Registers the gateway for everyone on this machine, as the active one
#      (/etc/openshell). It has the server's name and is reached over the
#      tailnet (on the server itself, over its own loopback).
#   3. Brings its client certificate to the main user. The server's gateway
#      makes its certificates on its first start, and here
#      matrix-openshell-certificate copies the client one from the server's
#      home (/mnt/ssh-<server>) whenever it is missing or changed: at every
#      switch and boot, and every 15 minutes while the server is away. On the
#      server itself, modules/server/openshell puts it there.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/openshell ];
#              The server imports it itself (modules/server/openshell). Needs
#              matrix/system/ssh.nix, which makes /mnt/ssh-<server>.
# Settings:    user, serverDnsName and reachable, in the host file (on the
#              server, modules/server/openshell sets what it needs). The host
#              also passes on the key maker of `matrix vault create-key t3`:
#                programs.nx-vault.keyMakers.t3 = config.programs.openshell.keyMaker;
#
# Then, with nothing to set up: openshell sandbox create --provider claude -- claude
{ config, pkgs, lib, ... }:
let
  cfg = config.programs.openshell;

  home = config.users.users.${cfg.user}.home;   # the main user's

  onServer = cfg.server == config.networking.hostName;
  endpoint =
    if onServer
    then "https://127.0.0.1:${toString cfg.port}"
    else "https://${cfg.serverDnsName}:${toString cfg.port}";

  # `matrix vault create-key t3` (keyMaker): a one-time pairing link for T3 Code (modules/server/t3code), made by
  # T3 Code in its sandbox on the server, through this gateway, and put into the vault as the login matrix-key-t3code_pairing; its link
  # opens on the device that should be paired (Bitwarden's launch button, or the QR code printed here).
  t3BaseUrl = "http://${cfg.serverDnsName}:${toString cfg.t3code.port}";
  t3Maker = pkgs.writeShellApplication {
    name = "matrix-vault-key-t3";
    runtimeInputs = [ (pkgs.callPackage ./package.nix { }) pkgs.openssh pkgs.jq pkgs.qrencode pkgs.coreutils ];
    text = ''
      gateway=${lib.escapeShellArg cfg.server}
      sandbox=${lib.escapeShellArg cfg.t3code.sandbox}
      base_url=${lib.escapeShellArg t3BaseUrl}
      label="vault $(date +%Y-%m-%d)"

      if ! answer="$(openshell sandbox exec -n "$sandbox" --no-tty --no-login-shell -g "$gateway" \
          -- t3 auth pairing create --base-url "$base_url" --ttl 7d --label "$label" --json </dev/null)"; then
        echo "T3 Code in the sandbox $sandbox on $gateway made no pairing link (does matrix-server-t3code run there?)." >&2
        exit 1
      fi
      url="$(jq -r '.pairUrl // empty' <<<"$answer" 2>/dev/null || true)"
      credential="$(jq -r '.credential // empty' <<<"$answer" 2>/dev/null || true)"
      expires="$(jq -r '.expiresAt // empty' <<<"$answer" 2>/dev/null || true)"
      if [ -z "$url" ] || [ -z "$credential" ]; then
        echo "T3 Code answered without a link: $answer" >&2
        exit 1
      fi

      {
        echo "T3 Code pairing link (one device, until ''${expires%%T*}):"
        echo "  $url"
        qrencode -t ANSIUTF8 "$url"
        echo "Open it on the device: from the vault (the login matrix-key-t3code_pairing), or scan the code with the phone app."
      } >&2

      jq -n --arg label "$label" --arg credential "$credential" --arg url "$url" --arg base "$base_url" \
        --arg expiry "''${expires%%T*}" '{items: [{
          name: "matrix-key-t3code_pairing", kind: "login", user: $label, password: $credential, urls: [$url, $base],
          notes: "A one-time T3 Code pairing link: open it on the device to pair (or paste it into Add environment). matrix vault create-key t3 makes a new one.",
          fields: {expiry: $expiry, generate: "matrix vault create-key t3"}
        }]}'
    '';
  };

  # The user's copy of the client certificate, where openshell looks for it.
  certificateDir = "${home}/.config/openshell/gateways/${cfg.server}/mtls";

  certificateScript = pkgs.writeShellApplication {
    name = "matrix-openshell-certificate";
    runtimeInputs = [ pkgs.coreutils pkgs.diffutils ];
    text = ''
      server=${lib.escapeShellArg cfg.server}
      source=${lib.escapeShellArg "/mnt/ssh-${cfg.server}/.config/openshell/gateways/${cfg.server}/mtls"}
      target=${lib.escapeShellArg certificateDir}
    '' + import ./certificate-script.nix { };
  };
in
{
  options.programs.openshell = {
    server = lib.mkOption {
      type = lib.types.str;
      default = "mjolnir";
      description = ''
        The machine whose OpenShell gateway this one uses, by its name (hosts/<name>).

        The gateway has that name in `openshell` too (`openshell gateway list`).
      '';
    };

    serverDnsName = lib.mkOption {
      type = lib.types.str;
      example = "mjolnir.tail1234.ts.net";
      description = "The server's MagicDNS name, where this machine reaches its gateway and T3 Code. Set it in the host file.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      description = "The main user, who gets the gateway's client certificate. Set it in the host file.";
    };

    reachable = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      example = [ "mjolnir" ];
      description = "The machines this one may reach, by name: the server must be one of them. Set it in the host file.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8016;
      description = "Port of the server's gateway: services.openshell.port there.";
    };

    t3code = {
      sandbox = lib.mkOption {
        type = lib.types.str;
        default = "t3";
        description = "T3 Code's sandbox on the server (services.t3code.sandboxName there), for matrix vault create-key t3.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 3773;
        description = "Port T3 Code answers on at the server (services.t3code.port there), for its pairing links.";
      };
    };

    keyMaker = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      default = {
        description = "A one-time T3 Code pairing link (7 days), as the login matrix-key-t3code_pairing: open it on the device to pair";
        program = t3Maker;
      };
      defaultText = lib.literalExpression ''{ description = "A one-time T3 Code pairing link …"; program = <matrix-vault-key-t3>; }'';
      description = "The key maker of `matrix vault create-key t3`: the host passes it on as programs.nx-vault.keyMakers.t3.";
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          # Its client certificate comes from the server's home over SSH (/mnt/ssh-<server>).
          assertion = onServer || builtins.elem cfg.server cfg.reachable;
          message = ''
            programs.openshell.server = "${cfg.server}", which this machine may not reach (not in
            programs.openshell.reachable): it could neither mount it nor use its gateway.
          '';
        }
        {
          assertion = onServer || config.services ? ssh;
          message = ''
            programs.openshell copies the gateway's client certificate from
            /mnt/ssh-${cfg.server}, which matrix/system/ssh.nix makes:
            import that in this host too.
          '';
        }
      ];

      environment.systemPackages = [ (pkgs.callPackage ./package.nix { }) ];

      # The gateway for every user. A user's own choice (`openshell gateway
      # select`, kept in ~/.config/openshell) still wins.
      environment.etc."openshell/active_gateway".text = cfg.server;
      environment.etc."openshell/gateways/${cfg.server}/metadata.json".text = builtins.toJSON {
        name = cfg.server;
        gateway_endpoint = endpoint;
        is_remote = !onServer;
        gateway_port = 0;
        auth_mode = "mtls";
      };
    }

    (lib.mkIf (!onServer) {
      systemd.services.matrix-openshell-certificate = {
        description = "Copy the client certificate of ${cfg.server}'s OpenShell gateway";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          User = cfg.user;
          ExecStart = lib.getExe certificateScript;
        };
      };

      systemd.timers.matrix-openshell-certificate = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = "15min";
        };
      };
    })
  ];
}
