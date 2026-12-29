# fingerprint-sudo — approve sudo over SSH with a reader on another computer.
#
# Use it: import on both NixOS hosts: imports = [ …/matrix/system/fingerprint-sudo ];
# Set matrix.machine.sudoReaders on the destination. On the reader use
# matrix/home/ssh and fprintd, then run matrix vault create-key fingerprint-sudo.
# Rebuild the destination to trust the new public key.
{ config, lib, pkgs, ... }:
let
  name = config.networking.hostName;
  net = (import ../../helpers/network-helper.nix { }).forHost name;
  vault = import ../../helpers/vault.nix { };
  user = net.self.user;
  targets = lib.attrNames (lib.filterAttrs
    (_: h: h.nixos && lib.elem name h.machine.sudoReaders) net.reachable);
  readers = lib.attrNames (lib.filterAttrs
    (reader: h: h.nixos && lib.elem reader config.matrix.machine.sudoReaders) net.reachedBy);
  item = reader: target: "config-fingerprint-sudo-${reader}-to-${target}";
  keys = lib.filter (key: key != null) (map
    (reader: vault.${item reader name}.pub or null) readers);

  # Never put a private signing key in a derivation, the vault or the
  # user's SSH directory. Repeating setup keeps each existing pairing.
  keyDir = "/var/lib/matrix-fingerprint-sudo";
  publish = pkgs.writeShellApplication {
    name = "matrix-vault-key-fingerprint-sudo";
    runtimeInputs = with pkgs; [ coreutils openssh jq util-linux ];
    text = ''
      if (( EUID != 0 )); then exec /run/wrappers/bin/sudo "$0"; fi
      umask 077
      install -d -m 0700 ${keyDir}
      cd ${keyDir}
      exec 9<.
      flock -x 9
      targets=(${lib.escapeShellArgs targets})
      for target in "''${targets[@]}"; do
        if [[ ! -e "$target" ]]; then
          ssh-keygen -q -t ed25519 -N "" -C "" -f "$target"
        fi
        public="$(ssh-keygen -y -f "$target")"
        jq -n --arg name "${item name "$target"}" --arg public "$public" \
          '{name: $name, fields: {pub: $public, expiry: "never", generate: "matrix vault create-key fingerprint-sudo"}}'
      done | jq -s '{items: .}'
    '';
  };

  python = pkgs.python3.withPackages (p: [ p.cryptography ]);
  unit = target: "matrix-fingerprint-sudo-${target}";
  forTargets = suffix: make: lib.listToAttrs (map
    (target: lib.nameValuePair (unit target + suffix) (make target)) targets);
in
{
  imports = [ ../machine.nix ../nx-vault ];

  config = lib.mkMerge [
    # The reader. Each SSH connection can reach only its destination's
    # signing socket. The ordinary login agent is never forwarded.
    (lib.mkIf (targets != [ ]) {
      assertions = [{
        assertion = config.services.fprintd.enable;
        message = "A machine using ${name} as a sudo reader needs fprintd running on ${name}.";
      }];
      programs.nx-vault.keyMakers.fingerprint-sudo = {
        description = "Pair this fingerprint reader with the computers that accept it for sudo";
        program = publish;
      };

      # Exactly one authentication module. A password, an existing sudo
      # timestamp or a root caller must never count as a fingerprint.
      security.pam.services.matrix-fingerprint-sudo = {
        useDefaultRules = false;
        rules.auth.fprintd = {
          order = 100;
          control = "required";
          modulePath = "${config.services.fprintd.package}/lib/security/pam_fprintd.so";
          args = [ "max-tries=1" "timeout=12" ];
        };
      };
      systemd.sockets = forTargets "" (target: {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/${unit target}.sock" ];
        socketConfig = {
          Accept = true;
          SocketUser = user;
          SocketMode = "0600";
          MaxConnections = 8;
          RemoveOnStop = true;
        };
      });
      systemd.services = forTargets "@" (target: {
        description = "Check one fingerprint request for sudo on ${target}";
        path = [ pkgs.pamtester pkgs.systemd pkgs.libnotify ];
        unitConfig.ConditionPathExists = "${keyDir}/${target}";
        serviceConfig = {
          ExecStart = "${python}/bin/python3 -I ${./agent.py} ${user} ${target}";
          LoadCredential = [ "key:${keyDir}/${target}" ];
          StandardInput = "socket";
          StandardOutput = "socket";
          StandardError = "journal";
          RuntimeDirectory = "matrix-fingerprint-sudo";
          RuntimeDirectoryMode = "0700";
          RuntimeMaxSec = 30;
          NoNewPrivileges = true;
          PrivateNetwork = true;
          PrivateTmp = true;
          PrivateDevices = true;
          # The deprivileged notification needs the user's /run/user/<uid>/bus.
          InaccessiblePaths = [ "-/home" "-/root" ];
          ProtectSystem = "strict";
          RestrictAddressFamilies = [ "AF_UNIX" ];
          CapabilityBoundingSet = [ "CAP_SETUID" "CAP_SETGID" ];
          UMask = "0077";
        };
      });
    })

    # The destination. Only the owner's sudo stack accepts the paired
    # public keys. A missing key leaves the normal password rule in place.
    (lib.mkIf (keys != [ ]) {
      assertions = [{
        assertion = lib.all (key: builtins.match "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}" key != null) keys;
        message = "Check the fingerprint sudo public keys for ${name} in the vault.";
      }];
      environment.etc."matrix-fingerprint-sudo/${user}".text = lib.concatLines keys;
      security.pam = {
        rssh = {
          enable = true;
          settings = {
            auth_key_file = "/etc/matrix-fingerprint-sudo/$user";
            cue = true;
            cue_prompt = "Touch the fingerprint reader for sudo on ${name}, or wait for the password prompt.";
          };
        };
        services.sudo.rssh = true;
      };
    })
  ];
}
