# cli-cloud — command-line tools for cloud providers (Google Cloud SDK).
# Kept out of cli-base: they are big and only useful with an account.
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/cli-cloud.nix ];
{ config, pkgs, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
      google-cloud-sdk
    ];
  };
}
