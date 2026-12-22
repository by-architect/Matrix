# openvpn — installs the OpenVPN client program. It sets up no tunnel itself.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/network/openvpn.nix ];
{ config, system, pkgs, lib, ... }:

let
  cfg = config.programs.openvpn;
in
{

  config = {
    # services.openvpn.servers = {
    #   myVPN = {
    #     config = "config /root/nixos/openvpn/myVPN.conf";
    #     autoStart = false; # set true if you want it to start on boot
    #     updateResolvConf = true; # fixes DNS resolution over the VPN
    #   };
    # };

    environment.systemPackages = with pkgs; [
      openvpn
    ];

  };
}
