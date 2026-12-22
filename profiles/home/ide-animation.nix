# ide-animation — 3D and game tools: Blender and Unity Hub.
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/ide-animation.nix ];
{ config, pkgs, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
    blender
    unityhub
    ];
  };
}
