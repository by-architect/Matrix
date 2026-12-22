# python — a Python environment; each file here is one.
#
# How it works:
#   1. main-env.nix: a general Python with science and Google AI packages.
#      Importing this folder gives that one.
#   2. nvim-env.nix: a small Python for Neovim tools, imported by its own path
#      instead (…/apps/python/nvim-env.nix).
#   3. Each installs its own `python3`, so import only one of them.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/python ];
{ ... }:

{
  imports = [
    ./main-env.nix
  ];
}
