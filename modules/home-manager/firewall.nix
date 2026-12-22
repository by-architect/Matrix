# firewall — lets a home-manager app ask for open firewall ports.
#
# How it works:
#   1. A home-manager module cannot change the system firewall itself.
#   2. So an app (KDE Connect, Syncthing, …) lists the ports it needs here,
#      in home-manager's own `networking.firewall`, the same names NixOS
#      uses, usually behind its own `openFirewall`.
#   3. The host file copies these lists into the system's
#      `networking.firewall` (inherit them from
#      home-manager.users.<user>.networking.firewall), so the ports are
#      opened on the next rebuild.
#
# Nothing to set: every host imports it in home-manager.users.<user>, and an
# app fills these lists when it is imported.
{ lib, ... }:
let
  portRange = lib.types.submodule {
    options = {
      from = lib.mkOption { type = lib.types.port; description = "First port of the range."; };
      to = lib.mkOption { type = lib.types.port; description = "Last port of the range."; };
    };
  };
in
{
  options.networking.firewall = {
    allowedTCPPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ ];
      description = "TCP ports home-manager apps need open.";
    };
    allowedUDPPorts = lib.mkOption {
      type = lib.types.listOf lib.types.port;
      default = [ ];
      description = "UDP ports home-manager apps need open.";
    };
    allowedTCPPortRanges = lib.mkOption {
      type = lib.types.listOf portRange;
      default = [ ];
      description = "TCP port ranges home-manager apps need open.";
    };
    allowedUDPPortRanges = lib.mkOption {
      type = lib.types.listOf portRange;
      default = [ ];
      description = "UDP port ranges home-manager apps need open.";
    };
  };
}
