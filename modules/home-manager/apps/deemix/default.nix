# deemix — a command-line music downloader for Deezer.
#
# How it works:
#   1. Installs deemix (with enable), patched to download again: Deezer's track
#      data now often comes with an empty MEDIA list (it held the 30-second
#      preview link), and deezer-py 1.3.7 read MEDIA[0] unguarded, so every
#      download stopped with "list index out of range" before a file was
#      written. The preview link is not used to download, so a missing one is
#      left empty. Other modules take the same deemix from `package`
#      (storage-manager does), whether or not enable is on. A copy the host
#      file sets there (one that goes through the VPN) is what they run too.
#   2. On every rebuild, writes your Deezer login cookie (the ARL, `arl`)
#      to ~/.config/deemix/.arl, readable only by you.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/deemix ];
#              with the login cookie: programs.deemix.arl = vault."<item>".key;
# Settings:    arl, in the host file from the vault
{ lib, config, pkgs, ... }:
let
  cfg = config.programs.deemix;

  # deemix with its Deezer library patched (1. above).
  python = pkgs.python313Packages;
  deezer-py = python.deezer-py.overridePythonAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace deezer/utils.py \
        --replace-fail "result['preview'] = track['MEDIA'][0]['HREF']" \
                       "result['preview'] = (track.get('MEDIA') or [{}])[0].get('HREF')"
    '';
  });
in
{
  options.programs.deemix = {
    enable = lib.mkEnableOption "the deemix command, with its Deezer login cookie in ~/.config/deemix";

    package = lib.mkOption {
      type = lib.types.package;
      default = python.deemix.override { inherit deezer-py; };
      defaultText = lib.literalExpression "deemix, with deezer-py patched to download again";
      description = "The deemix this module installs, and other modules (storage-manager) run.";
    };

    arl = lib.mkOption {
      type = lib.types.str;
      description = "The Deezer login cookie (ARL) deemix signs in with, when enable is on. Private: set it in the host file from the vault.";
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [
      cfg.package
    ];

    home.activation.deemixArl = config.lib.dag.entryAfter [ "writeBoundary" ] ''
      install -d -m 700 $HOME/.config/deemix
      install -m 600 /dev/null $HOME/.config/deemix/.arl
      printf '%s' ${pkgs.lib.escapeShellArg cfg.arl} > $HOME/.config/deemix/.arl
    '';
  };
}
