# fct for the browser: every download the browser starts is done by aria2c
# instead, with fct's live progress (`fct status`, the bar) and log record.
# Part of the fct module (default.nix).
#
# How it works:
#   1. A small add-on (browser-extension/) sees each new download, stops the
#      browser's own, and hands the address, the file name the browser
#      picked, the referrer and the site's cookies to fct-browser-host.
#   2. fct-browser-host (native messaging: the browser starts it and talks to
#      it on stdin/stdout, only for this add-on) starts fct-download in a
#      transient user unit, so closing the browser does not stop it.
#   3. fct-download runs aria2c (8 connections, as fct-curl does) into
#      <file>.fct-part, renames it when complete, writes the fct record and
#      shows a notification.
#   Left to the browser: private windows, blob:/data: addresses, forms
#   (POST), "Save Page As", and a download started again within 10 minutes
#   (aria2c failed on it). The add-on's toolbar button turns it off and on.
#
# Zen gets the add-on by itself (apps/zen installs `extension` through its
# policies). Another Firefox-based browser reads the same native messaging
# file, but needs the add-on installed by hand. qutebrowser has no add-ons:
# a hook in its config.py and matrix-download send fct-browser-host the same
# request (apps/qutebrowser, downloads-hook.nix and download-script.nix).
#
# On by default with fct:  programs.fct.browser.enable = false;
{ config, pkgs, lib, hostName, ... }:

let
  cfg = config.programs.fct.browser;

  fct = import ./lib.nix {
    inherit pkgs lib hostName;
    logPath = config.programs.fct.logPath;
  };

  download = fct.mkApp {
    name = "fct-download";
    description = "one download handed over by a program, done by aria2c";
    usage = "fct-download --out <file> [--referer <url>] [--user-agent <text>] [--cookies <file>] [--from <program>] <url>";
    text = import ./download-script.nix { };
    runtimeInputs = with pkgs; [ aria2 libnotify ];
  };

  host = fct.mkApp {
    name = "fct-browser-host";
    description = "the browser add-on's way to hand a download to fct-download";
    # setsid (util-linux) comes with every printer tool.
    text = import ./browser-host-script.nix { downloadPath = "${download}/bin/fct-download"; };
  };

  extensionId = "fct-downloads@matrix";
  nativeHost = "fct_downloads";

  # Unsigned: Zen loads it because its policies turn the signature check off
  # (apps/zen). Zen installs it again only when the version in
  # manifest.json goes up, so raise it with every change to the add-on.
  xpi = pkgs.runCommand "fct-downloads.xpi" { nativeBuildInputs = [ pkgs.zip ]; } ''
    cd ${./browser-extension}
    zip -q -X -r "$out" .
  '';
in
{
  options.programs.fct.browser = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Hand every download the browser starts to aria2c, through fct.

        It then shows in `fct status` and the bar, and gets a record in
        `fct log commands`. Zen installs the add-on that does it by itself.
      '';
    };

    extensionId = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = extensionId;
      description = "The add-on's id, for the browser's policies.";
    };

    extension = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = xpi;
      defaultText = lib.literalExpression "the add-on built from browser-extension/";
      description = "The add-on itself, an .xpi file, for the browser's policies.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ download host ];

    # Where Firefox-based browsers, Zen too, look for the programs an add-on
    # may start.
    home.file.".mozilla/native-messaging-hosts/${nativeHost}.json".text = builtins.toJSON {
      name = nativeHost;
      description = "Hands the browser's downloads to fct-download (aria2c)";
      path = "${host}/bin/fct-browser-host";
      type = "stdio";
      allowed_extensions = [ extensionId ];
    };
  };
}
