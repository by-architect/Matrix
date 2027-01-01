# Exercise both modules without fetching the browser, flake or a host's vault.
let
  lib = import <nixpkgs/lib>;
  args = {
    inherit lib;
    config = { };
    options = { };
    pkgs = {
      writeShellApplication = args: args;
    };
    inputs = { };
    system = builtins.currentSystem;
  };
  zen = import ../modules/home-manager/apps/zen args;
  qute = options: import ../modules/home-manager/apps/qutebrowser (args // { inherit options; });
  combined = qute zen.options;
  defaultsToQute = module: module.options.programs.qutebrowser.defaultBrowser.default;
  session = options: config: (import ../modules/home-manager/desktop/main/session.nix {
    inherit config options lib;
  }).browser;
  both = {
    programs.qutebrowser.defaultBrowser = defaultsToQute combined;
  };
  browser = session zen.options both;
  cli = builtins.elemAt zen.config.home.packages 1;
in
assert defaultsToQute (qute { });
assert !(defaultsToQute combined);
assert (session { } { }) == null;
assert (session zen.options { }).command == "zen-beta";
assert (session zen.options { programs.qutebrowser.defaultBrowser = true; }).command == "qutebrowser";
assert browser.command == "zen-beta" && builtins.match browser.appId "zen-beta" != null;
assert zen.config.home.sessionVariables.BROWSER.content == browser.command;
assert lib.all (mime: zen.config.xdg.mimeApps.defaultApplications.${mime}.content == "zen-beta.desktop")
  [ "text/html" "application/xhtml+xml" "x-scheme-handler/http" "x-scheme-handler/https" ];
assert cli.name == "zen-qute-shortcuts";
{
  inherit (cli) text;
  keys = builtins.attrNames combined.config.programs.qutebrowser.keyBindings.normal;
}
