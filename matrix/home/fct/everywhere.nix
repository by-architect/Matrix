# fct everywhere: logs cp, mv, rm, rsync, scp, curl, wget, aria2c and
# git clone run by any program of yours — scripts, editors, user services,
# this repo's own tools — not only the ones you type. Part of the fct module
# (default.nix).
#
# How it works:
#   1. A folder of shims (shim-script.nix), one per command, goes first on
#      PATH: in every shell (home.sessionPath) and in every user service
#      (environment.d, read by `systemd --user`). For git only `clone` is
#      logged; every other git command goes straight through.
#   2. This repo's tools put their own coreutils first on PATH, so the shared
#      printer helper puts the shim folder back in front when it exists
#      (~/.local/share/fct/bin, linked below).
#   3. A shim runs the real command untouched, then fct-note writes one
#      record to the same log as the shell wrappers (`fct log commands`).
#      Your interactive zsh still gets the full wrappers (progress, trash).
#   Programs that call the kernel directly, or set their own PATH (system
#   services, Nautilus): fct-watch sees those (`fct log all`).
#
# On by default with fct:  programs.fct.everywhere.enable = false;
# turns it off. FCT_DISABLE=1 skips it for one command or one service.
{ config, pkgs, lib, hostName, ... }:

let
  cfg = config.programs.fct.everywhere;
  home = config.home.homeDirectory;

  fct = import ./lib.nix {
    inherit pkgs lib hostName;
    logPath = config.programs.fct.logPath;
  };

  note = fct.mkApp {
    name = "fct-note";
    description = "write the record for a command the fct shim let through";
    usage = "fct-note <command> <exit status> <caller pid> <caller> <folder> -- <arguments...>";
    text = ''
      FCT_NOTE_LIMIT=${toString cfg.maxRecordsPerMinute}
    '' + import ./note-script.nix { };
    runtimeInputs = with pkgs; [ findutils gnused ];
  };

  expandHome = p:
    if p == "~" then home
    else if lib.hasPrefix "~/" p then home + lib.removePrefix "~" p
    else p;

  shim = pkgs.writeScript "fct-shim" (''
    #!${pkgs.bash}/bin/bash
  '' + import ./shim-script.nix {
    notePath = "${note}/bin/fct-note";
    ignore = lib.escapeShellArgs (map expandHome cfg.ignore);
  });

  shims = pkgs.runCommand "fct-shims" { } ''
    mkdir -p $out/bin
    touch $out/bin/.fct-shims
    for c in ${lib.escapeShellArgs cfg.commands}; do
      ln -s ${shim} "$out/bin/$c"
    done
  '';

  # The fixed path the printer helper looks for. A link to the store, so it
  # follows every rebuild.
  shimDir = "${home}/.local/share/fct/bin";
in
{
  options.programs.fct.everywhere = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Log these commands when any of your programs runs them, not only
        your shell.

        The command itself runs exactly as before; only a record is added.
      '';
    };

    commands = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "cp" "mv" "rm" "rsync" "scp" "curl" "wget" "aria2c" "git" ];
      description = ''
        Commands that get a shim.

        Each must have a real program of the same name further down PATH.
        For git only `git clone` is logged; every other git command is
        handed straight to git.
      '';
    };

    ignore = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # Trash and state: fct's own. matrix: every tool's logs, rewritten
      # by the tools themselves all day. The rest: package caches (Go and
      # pub clone their git dependencies into theirs).
      default = [
        "~/.local/share/Trash"
        "~/.local/state"
        "~/.local/share/matrix"
        "~/.npm"
        "~/.cargo"
        "~/.gradle"
        "~/go/pkg"
        "~/.pub-cache"
      ];
      example = [ "~/Projects/big-build" ];
      description = ''
        Folders whose changes are not logged. `~/` is the home folder.

        A command is skipped only when every path it names is inside one of
        these (or in /tmp, /run, /nix, caches and the runtime folder, which
        are always skipped).
      '';
    };

    maxRecordsPerMinute = lib.mkOption {
      type = lib.types.ints.positive;
      default = 120;
      description = ''
        Most shim records written per minute.

        Past this, one warn record says the rest of that minute was skipped.
        fct-watch still sees the changes themselves.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ note ];

    home.file.".local/share/fct/bin".source = "${shims}/bin";

    # Shells: before every other PATH entry the home config adds.
    home.sessionPath = lib.mkBefore [ shimDir ];

    # User services and apps started by `systemd --user`.
    #
    # Its own environment.d file, numbered after NixOS's. systemd reads every
    # environment.d file in name order across all its folders, and NixOS
    # ships /etc/environment.d/50-systemd-path.conf, which sets PATH from
    # scratch. Through `systemd.user.sessionVariables` this landed in
    # 10-home-manager.conf, was read first, and was overwritten by the 50 —
    # so no user service ever had the shims, and only what was typed in a
    # shell reached the log. The manager reads these when it starts: log
    # out and in (or reboot) once for a change here to reach services.
    xdg.configFile."environment.d/90-fct-shims.conf".text = ''
      PATH=${shimDir}:''${PATH}
    '';
  };
}
