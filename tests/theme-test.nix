# Evaluate the templates without a host, vault, display or package builds.
# test_matrix_theme.py uses the result to run the packaged CLI locally.
let
  lib = import <nixpkgs/lib>;
  pkgs = {
    writeText = _: text: text;
    # Only the Dark Reader startup script contains colors. Skip downloading
    # the library and exercise its actual options and early CSS.
    fetchurl = _: "/test/darkreader";
    runCommand = _: _: script: script;
    python3 = "/test/python";
  };
  apps = [
    ../matrix/home/zsh
    ../matrix/home/path-picker
    ../modules/home-manager/apps/ghostty
    ../modules/home-manager/apps/wezterm
    ../modules/home-manager/apps/picker
    ../modules/home-manager/apps/tmux
    ../modules/home-manager/apps/nvim
    ../modules/home-manager/apps/rmpc
    ../modules/home-manager/apps/qutebrowser
    ../modules/home-manager/desktop/main/gtk
  ];
  config.xdg.configHome = "/test/config";
  app = path: (import path {
    inherit config lib pkgs;
    inputs = { };
    options = { };
    hostName = "example";
  }).config;
  templates = lib.mergeAttrsList (map (path: (app path).programs.matrix-theme.templates) apps);
  asText = _: file: if builtins.isPath file then builtins.readFile file else file;
  printer = import ../matrix/helpers/printer-helper.nix {
    inherit lib;
    pkgs = pkgs // {
      writeText = _: text: "<<'HELP'\n${text}\nHELP\n";
      writeShellApplication = args: args;
    };
  };
  cli = import ../matrix/system/matrix/theme.nix { inherit printer pkgs; };
in
{
  templates = builtins.mapAttrs asText templates;
  inherit (cli) text excludeShellChecks;
  dispatcher = import ../matrix/system/matrix/matrix-script.nix { };
  ghostty = (app ../modules/home-manager/apps/ghostty).programs.ghostty.settings;
  wezterm = (app ../modules/home-manager/apps/wezterm).programs.wezterm.extraConfig;
  tmux = (app ../modules/home-manager/apps/tmux).programs.tmux.sharedConfig;
}
