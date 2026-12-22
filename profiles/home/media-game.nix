# media-game — games: Steam and Lutris, plus Wine tools for Windows games.
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/media-game.nix ];
{ config, pkgs, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
      lutris
      steam
      # Wine helpers for Windows games.
      winetricks
      bottles
    ];
  };
}
