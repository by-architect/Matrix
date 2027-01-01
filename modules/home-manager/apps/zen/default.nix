# zen — the default web browser for the desktop, links and web pages.
#
# How it works:
#   1. Installs Zen from the zen-browser flake input (`package`; the host
#      file may set a copy of it that goes through the VPN).
#   2. Makes Zen (zen-beta.desktop) open web pages and http/https links,
#      unless programs.qutebrowser.defaultBrowser is explicitly enabled.
#   3. With fct (apps/fct) imported, Zen installs fct's downloads add-on by
#      itself, through its policies: every download is done by aria2c and
#      shows in `fct status` and the bar. The add-on is not signed by
#      Mozilla, so the policies also turn Zen's signature check off
#      (xpinstall.signatures.required; Zen, unlike Firefox, honours it).
#      Other add-ons are left as they are.
#   4. Run zen-qute-shortcuts with Zen closed to use qutebrowser keys.
#      The command keeps a backup alongside the native shortcuts file.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/zen ];
{ lib, config, pkgs, inputs, system, ... }:

let
  cfg = config.programs.zen;
  zenPackages = inputs.zen-browser.packages.${system};

  # 3 above. Null without fct, or with its browser part off.
  fctBrowser =
    let b = lib.attrByPath [ "programs" "fct" "browser" ] null config;
    in if b != null && b.enable then b else null;

  # Zen reads its policies next to the binary that runs, which is the
  # unwrapped package's (the launcher execs it), so they go there, as the
  # flake's own home-manager module does; then the flake's wrapper on top.
  zen =
    if fctBrowser == null then zenPackages.default
    else
      import "${inputs.zen-browser}/wrap-zen.nix" pkgs.wrapFirefox
        (zenPackages.beta-unwrapped.override {
          policies = {
            Preferences."xpinstall.signatures.required" = {
              Value = false;
              Status = "locked";
            };
            ExtensionSettings.${fctBrowser.extensionId} = {
              installation_mode = "force_installed";
              install_url = "file://${fctBrowser.extension}";
            };
          };
        })
        { icon = "zen-browser"; };
in
{
  options.programs.zen = {
    package = lib.mkOption {
      type = lib.types.package;
      default = zen;
      defaultText = lib.literalExpression "Zen from the zen-browser flake input; with fct's browser part on, the build that installs fct's add-on";
      description = "The Zen build to install; a host may set its own copy.";
    };
  };

  config = {
    home.packages = [
      cfg.package
      (pkgs.writeShellApplication {
        name = "zen-qute-shortcuts";
        runtimeInputs = [ pkgs.python3 pkgs.procps ];
        text = ''exec python3 -I ${./shortcuts.py} "$@"'';
      })
    ];

    home.sessionVariables.BROWSER = lib.mkDefault "zen-beta";

    xdg.mimeApps = {
      enable = true;
      defaultApplications = lib.mapAttrs (_: lib.mkDefault) {
        "text/html" = "zen-beta.desktop";
        "text/xml" = "zen-beta.desktop";
        "application/xhtml+xml" = "zen-beta.desktop";
        "application/vnd.mozilla.xul+xml" = "zen-beta.desktop";
        "x-scheme-handler/http" = "zen-beta.desktop";
        "x-scheme-handler/https" = "zen-beta.desktop";
      };
    };
  };
}
