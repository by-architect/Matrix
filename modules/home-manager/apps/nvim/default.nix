# nvim — Neovim, with this repo's config, theme and language tools.
#
# How it works:
#   1. Links ./config to ~/.config/nvim (plugins, key maps, settings).
#   2. Its colors are in config/lua/theme.lua, which the plugins read.
#   3. Installs the compilers, language servers and tools the plugins need.
#   4. Adds `sudonvim`: nvim as root, but with your own config.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/nvim ];
{ config, pkgs, lib, ... }:

{
  imports = [ ../../theme ];

  config = {
    programs.matrix-theme.templates."nvim.json" = pkgs.writeText "nvim-theme" "@palette@";
    xdg.configFile."matrix/theme/nvim-default.json".source = ../../theme/profiles/dark.json;

    home.packages = with pkgs; [
      # nvim-treesitter builds its parsers with cc, so gcc is needed here too,
      # even on hosts without cli-system-programming (same package, no clash).
      # Do NOT add clang: it also ships bin/cc, and the two collide.
      gcc
      cmake
      gnumake
      # kotlin
      # kotlin-language-server   ## takes too much cpu
      wget
      jdk
      vimPlugins.omnisharp-extended-lsp-nvim
      #    jdk8
      #    jdk17
      nodejs_latest
      php
      cargo
      #python3Full


      dotnet-sdk_9
      omnisharp-roslyn


     sqlcl


      google-cloud-sdk
      go
      ruby
      unzip
      wl-clipboard
      lua54Packages.luarocks-nix
      tree-sitter
      lazygit
      ripgrep
      fd
      ghostscript
      imagemagick
      tectonic
      mermaid-cli
      sqlite
      brotli # Required for qmlls

      # (pkgs.writeShellScriptBin "qmlls-wrapped" ''
      #   export LD_LIBRARY_PATH=${pkgs.brotli}/lib:$LD_LIBRARY_PATH
      #   exec ${pkgs.kdePackages.full}/bin/qmlls "$@"
      # '')
      kdePackages.qwt
      kdePackages.qt6ct

      # DAP: C/C++ debugging through cpptools, so Mason does not fetch it
      (pkgs.writeShellScriptBin "OpenDebugAD7"
        "exec ${pkgs.vscode-extensions.ms-vscode.cpptools}/share/vscode/extensions/ms-vscode.cpptools/debugAdapters/bin/OpenDebugAD7 \"$@\"")

      # conform.nvim formatters
      biome
      markdown-toc

      # markdown LSP: from nixpkgs, not Mason -- Mason's marksman is a
      # self-contained .NET build that FailFasts on NixOS for lack of libicu.
      marksman

      # mason checkhealth: language runtimes for optional LSP/tooling
      phpPackages.composer
      julia

      # luarocks checkhealth: lua 5.1 interpreter
      lua5_1

      neovim
    ];


    xdg.configFile."nvim" = {
      source = ./config;
      recursive = true;
    };

    home.sessionVariables = {
      DOTNET_ROOT = "${pkgs.dotnet-sdk_9}/share/dotnet";
    };

    programs.zsh.shellAliases = {
      sudonvim = "export XDG_CONFIG_HOME=\"$HOME/.config\" && export XDG_DATA_HOME=\"$HOME/.local/share\" && export XDG_CACHE_HOME=\"$HOME/.cache\" && sudo -E nvim .";
    };
  };
}
