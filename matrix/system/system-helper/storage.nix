# The login user and the shell never join the storage group. Only the
# request service can connect to these host-only, single-purpose sockets.
{ storageGroup, home }:
{ config, lib, pkgs, ... }:
let
  # Keep the filesystem, process and device privileges separate. In
  # particular, no tool with capabilities can contact Docker or Nix.
  checks = {
    du = { package = pkgs.coreutils; capabilities = [ "CAP_DAC_READ_SEARCH" ]; };
    lsof = { package = pkgs.lsof; capabilities = [ "CAP_DAC_READ_SEARCH" "CAP_SYS_PTRACE" ]; };
    btrfs = { package = pkgs.btrfs-progs; capabilities = [ "CAP_SYS_ADMIN" ]; };
    docker = { package = config.virtualisation.docker.package; capabilities = ""; };
    nix = { package = config.nix.package; capabilities = ""; };
  };
  unit = kind: "matrix-system-helper-${kind}";
  sockets = lib.mapAttrs' (kind: _: lib.nameValuePair (unit kind) {
    wantedBy = [ "sockets.target" ];
    listenStreams = [ "/run/${unit kind}.sock" ];
    socketConfig = {
      Accept = true;
      SocketUser = "root";
      SocketGroup = storageGroup;
      SocketMode = "0660";
      MaxConnections = 2;
      RemoveOnStop = true;
    };
  }) checks;
in
{
  users.groups.${storageGroup} = { };
  systemd.sockets = sockets;
  systemd.services = lib.mapAttrs' (kind: check: lib.nameValuePair "${unit kind}@" {
    description = "Read one ${kind} storage report for system-helper";
    path = [ pkgs.coreutils check.package ];
    environment = lib.optionalAttrs (kind == "du") { HOME = home; };
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 -I ${./host.py} --storage ${kind}";
      User = "root";
      StandardInput = "socket";
      StandardOutput = "socket";
      StandardError = "journal";
      RuntimeMaxSec = 70;
      Nice = 10;
      IOSchedulingClass = "idle";
      NoNewPrivileges = true;
      CapabilityBoundingSet = check.capabilities;
      PrivateNetwork = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
      PrivateDevices = true;
      # Buildx keeps client state even for reports. Discard it after each request.
      PrivateTmp = kind == "docker" || kind == "nix";
      ProtectSystem = "strict";
      ProtectHome = if kind == "du" || kind == "lsof" then "read-only" else "yes";
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictNamespaces = true;
      SystemCallFilter = [ "~@mount" ];
      UMask = "0077";
      InaccessiblePaths = [ "-/run/matrix-vault" "-/var/lib/matrix-vault" ]
        ++ lib.optional (kind != "docker") "-/run/docker.sock"
        ++ lib.optional (kind != "nix") "-/nix/var/nix/daemon-socket";
    };
  }) checks;
}
