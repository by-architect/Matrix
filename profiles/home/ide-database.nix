# ide-database — a database client (DBeaver).
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/ide-database.nix ];
{ config, pkgs, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
      dbeaver-bin
    ];
  };
}
