# network-login — a warning with an "Open login page" button when the network
# this machine joined wants a sign-in before it lets it on the internet (a
# captive portal: hotels, cafes, trains), as Firefox and Zen give. It is part
# of qutebrowser: a thread in it while it runs (network-login-hook.nix, in
# config.py), nothing while it is closed. default.nix imports it;
# programs.qutebrowser.networkLogin turns it off.
{ config, lib, pkgs, ... }:

let
  cfg = config.programs.qutebrowser;
in
{
  options.programs.qutebrowser.networkLogin = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      While qutebrowser runs, warn when the network this machine joined wants
      a sign-in first (a captive portal), with a button that opens its login
      page in a new tab.
    '';
  };

  config = lib.mkIf cfg.networkLogin {
    programs.qutebrowser.extraConfig = import ./network-login-hook.nix {
      nmcli = "${pkgs.networkmanager}/bin/nmcli";
      notify = "${pkgs.libnotify}/bin/notify-send";
      gdbus = "${pkgs.glib}/bin/gdbus";
    };
  };
}
