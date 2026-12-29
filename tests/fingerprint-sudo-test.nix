# Evaluate both sides with the test vault from test_fingerprint_sudo.py.
{ nixpkgs ? <nixpkgs>, homeManager ? (builtins.getFlake (toString ../.)).inputs.home-manager.outPath }:
let
  pkgs = import nixpkgs { };
  inherit (pkgs) lib;
  module = ../matrix/system/fingerprint-sudo;
  host = hostName: import (../hosts + "/${hostName}") {
    inherit pkgs lib hostName;
    inputs = { };
    config = { };
    pkgs-unstable = pkgs;
    system = pkgs.stdenv.hostPlatform.system;
  };
  evaluate = name: readers: (import (nixpkgs + "/nixos/lib/eval-config.nix") {
    modules = [
      module
      (homeManager + "/nixos")
      {
        imports = lib.optional (name == "nebuchadnezzar") ../modules/system/hardware/gxfp;
        networking.hostName = name;
        boot.isContainer = true;
        system.stateVersion = "26.11";
        matrix.machine.sudoReaders = readers;
        services.openssh.enable = true;
        users.users.owner.isNormalUser = true;
        home-manager = {
          useGlobalPkgs = true;
          extraSpecialArgs.hostName = name;
          users.owner = {
            imports = [ ../matrix/home/ssh ];
            home.stateVersion = "26.11";
            programs.ssh = { knownHosts = ""; knownHostsOld = ""; privateKey = ""; publicKey = ""; };
          };
        };
      }
    ] ++ lib.optional (name == "nebuchadnezzar") {
      hardware.gxfp.psk = lib.concatStrings (lib.replicate 64 "0");
    };
  }).config;
  laptop = evaluate "nebuchadnezzar" [ ];
  server = evaluate "mjolnir" (host "mjolnir").matrix.machine.sudoReaders;
  untrusted = evaluate "mjolnir" [ "osiris" "logos" ];
  socket = laptop.systemd.sockets.matrix-fingerprint-sudo-mjolnir;
  service = laptop.systemd.services."matrix-fingerprint-sudo-mjolnir@".serviceConfig;
  pam = server.security.pam.services;
in
assert lib.elem module (host "nebuchadnezzar").imports;
assert lib.elem ../modules/system/hardware/gxfp (host "nebuchadnezzar").imports;
assert lib.elem module (host "mjolnir").imports;
assert lib.elem ../matrix/home/ssh (host "nebuchadnezzar").home-manager.users.owner.imports;
assert lib.all (a: a.assertion) (laptop.assertions ++ server.assertions);
assert socket.socketConfig.SocketUser == "owner" && socket.socketConfig.SocketMode == "0600";
assert socket.socketConfig.Accept && service.StandardInput == "socket";
assert laptop.security.pam.services.matrix-fingerprint-sudo.rules.auth.fprintd.modulePath ==
  "${laptop.services.fprintd.package}/lib/security/pam_fprintd.so";
assert service.LoadCredential == [ "key:/var/lib/matrix-fingerprint-sudo/mjolnir" ];
assert !(laptop.systemd.sockets ? matrix-fingerprint-sudo-logos);
assert !(laptop.systemd.sockets ? matrix-fingerprint-sudo-osiris);
assert !(server.systemd.sockets ? matrix-fingerprint-sudo-nebuchadnezzar);
assert !untrusted.security.pam.rssh.enable;
assert !pam.sshd.rssh && !pam.su.rssh && !pam.sudo.fprintAuth;
assert pam.sudo.rssh -> lib.hasInfix "env_keep+=SSH_AUTH_SOCK" server.security.sudo.configFile;
{
  client = laptop.home-manager.users.owner.home.file.".ssh/config".text;
  maker = laptop.programs.nx-vault.keyMakers.fingerprint-sudo.program.text;
  fingerprint = laptop.security.pam.services.matrix-fingerprint-sudo.text;
  sudo = pam.sudo.text;
  keys = server.environment.etc."matrix-fingerprint-sudo/remote".text or null;
}
