# fct — cp, mv, rm, curl, wget, scp, rsync and git clone, with a log and a trash,
# and the browser's downloads done by aria2c with live progress.
#
# How it works:
#   1. In your interactive zsh these commands become thin wrappers (shell
#      functions) with live progress (`fct status`) and one record per
#      operation in the journal and logPath (`fct log commands`).
#   2. rm moves things to the trash instead of deleting (`fct trash`).
#   3. Options a wrapper does not know go to the real command, still logged.
#   4. Every other program of yours (scripts, editors, user services, this
#      repo's tools) runs the same commands through PATH shims: the real
#      command, unchanged, plus a record in the same log (everywhere.nix).
#      git goes through one too, and only `git clone` is logged.
#   5. Programs that bypass PATH, root's services and containers: the
#      fct-watch service (`fct log watch`). `fct log all` shows both.
#   6. The file picker (matrix/home/path-picker) copies and moves with its
#      own code, so it writes these same records and live files itself,
#      with paths on other machines as "mjolnir:/home/riley/…".
#   7. Every download the browser starts is handed to aria2c instead
#      (browser.nix): live progress in `fct status` and the bar, a record,
#      and a notification when it is done. Zen installs the add-on itself;
#      qutebrowser hands its downloads over the same way (apps/qutebrowser).
#   `command rm` or `\rm` skip the wrappers (the shim still logs);
#   FCT_DISABLE=1 skips both.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/fct ];
{ config, lib, pkgs, ... }:

let
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  # Declared once: the `fct` program below renders it at runtime from
  # MATRIX_HELP_SPEC, like every other tool.
  fctHelp = {
    name = "fct";
    description = "file change tracker";
    usage = "fct <command>";
    help = [
      {
        section = "Commands";
        items = [
          { action = "status"; desc = "Copies, moves and downloads running right now, on every machine (the file picker's too)"; }
          { action = "log <view>"; desc = "What was copied, moved, deleted or downloaded: commands, watch or all"; }
          { action = "trash <command>"; desc = "What rm moved aside: list, restore or empty"; }
          { action = "torrent <magnet>"; desc = "Download a magnet link or .torrent"; }
        ];
      }
      {
        section = "Browser";
        items = [
          { action = "downloads"; desc = "Every download Zen or qutebrowser starts is done by aria2c instead, and shows in fct status and the bar"; }
          { action = "toolbar button"; desc = "The fct downloads button in Zen turns it off (badge: off) and on again; in qutebrowser the runner (Alt+Enter) does"; }
          { action = "start it again"; desc = "Within 10 minutes of a failed download, the browser downloads it itself"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "command rm ..."; desc = "Real rm for one call (still logged)"; }
          { action = "git clone"; desc = "Logged as well, typed or run by any program; other git commands are not"; }
          { action = "FCT_DISABLE=1"; desc = "Turn the whole layer off, wrappers and logging"; }
        ];
      }
    ];

    # `fct log` and `fct trash` are groups, so each has a screen of its own:
    # given no view or command they show it rather than picking one.
    topics = [
      {
        name = "log";
        description = "What changed on disk, from every machine, newest first.";
        usage = "fct log <view> [--watch] [--json] [--error]";
        help = [
          {
            section = "Views";
            items = [
              { action = "commands"; desc = "cp, mv, rm, rsync, scp, curl, wget, aria2c and git clone, typed or run by any of your programs and user services, the browser's downloads, and the file picker's copies, moves and renames"; }
              { action = "watch"; desc = "Every file change any program made, root's services and containers too, as the kernel saw it (fct-watch)"; }
              { action = "all"; desc = "Both, merged into one timeline"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "--watch"; desc = "Follow new records live instead of paging through the history"; }
              { action = "--json"; desc = "One JSON record per line"; }
              { action = "--error"; desc = "Only records that failed or warned"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "same as"; desc = "matrix log file, matrix log file-watch, and both of them together"; }
            ];
          }
        ];
      }
      {
        name = "trash";
        description = "What rm moved aside: the FreeDesktop trash, so Nautilus restores from it too.";
        usage = "fct trash <command>";
        help = [
          {
            section = "Commands";
            items = [
              { action = "list"; desc = "Every trashed entry, newest first"; }
              { action = "restore <n|name>"; desc = "Put entry <n> back where it came from"; }
              { action = "empty"; desc = "Permanently delete everything in the trash"; }
              { action = "empty --older-than 30d"; desc = "Permanently delete entries older than 30 days"; }
            ];
          }
        ];
      }
    ];
    # Where fct actually puts things, answered by `fct help` itself
    # rather than by documentation that drifts. The trash and the history are
    # read from the same options the wrappers are built with, so the screen
    # cannot name a path the binaries are not using.
    paths = [
      { name = "trash"; path = "${config.xdg.dataHome}/Trash"; desc = "Where rm moves things — the FreeDesktop bin, so Nautilus restores them too"; }
      { name = "history"; path = config.programs.fct.logPath; desc = "Every event, one JSON record per line"; }
      { name = "live state"; path = "$XDG_RUNTIME_DIR/matrix/fct"; desc = "One file per running operation, read by `fct status`"; }
      { name = "shims"; path = "${config.home.homeDirectory}/.local/share/fct/bin"; desc = "First on PATH, so every program's cp/mv/rm (and git clone) is logged"; }
    ];
  };
in

{
  imports = [
    ./file-ops.nix
    ./download.nix
    ./transfer.nix
    ./everywhere.nix
    ./browser.nix
  ];

  # The log path stays under `programs.fct` rather than moving to
  # `programs.fct`: `services.matrix.logPaths` on
  # both hosts reads it from there, and a rename would be churn for its own sake.
  options.programs.fct.logPath = lib.mkOption {
    type = lib.types.str;
    default = "${config.home.homeDirectory}/.local/state/fct.json";
    description = ''
      File every fct event is appended to, one JSON record per line.

      Under the user's home rather than /var/log/matrix, where sync-backup-manager and security-manager
      write: the wrappers run as you, from an interactive shell, and a path
      only root can write to would mean every `cp` you type silently failing to
      log. List this path in `services.matrix.logPaths` to make
      `matrix log file` read it.

      Under `.local/state` rather than `.local/share/matrix`, the same choice
      storage-manager makes: this is one machine's own record of what it moved,
      not something another host reads, and `.local/share/matrix` is the
      directory the logs-to-storage pair ships elsewhere. Not host-named
      either, for the same reason — nothing else ever sees this file, so
      nothing can collide with it.
    '';
  };

  # Everything below is `config` because this module declares options above. A
  # home-manager module may have bare attributes or an options/config split,
  # never both.
  config = {
    # The wrappers carry their own runtimeInputs, but rsync and aria2 are worth
    # having directly on PATH too — aria2 otherwise only arrives via
    # profiles/cli-network.nix, which not every host imports.
    home.packages = with pkgs; [
      rsync
      aria2
      # A program, not a zsh function, so scripts and other shells have it.
      (printer.mkApp (fctHelp // {
        text = ''
          # -h answers at any depth: `fct log watch -h`, `fct trash restore -h`.
          if help_wanted "$@"; then help_output "$@"; exit 0; fi

          case "''${1:-}" in
            # A group: with no command it shows what it can do, rather than
            # guessing that listing was meant.
            trash)
              shift
              if [ $# -eq 0 ]; then help_output trash; exit 0; fi
              exec fct-trash "$@"
              ;;
            status) shift; exec matrix status current "$@" ;;
            log)
              shift
              # The view is the first word; everything else (--watch, --json,
              # --error) is for matrix log, which does the reading.
              view=""
              rest=()
              for arg in "$@"; do
                if [ -z "$view" ] && [ "''${arg#-}" = "$arg" ]; then view="$arg"; else rest+=("$arg"); fi
              done
              case "$view" in
                "") help_output log "''${rest[@]}" ;;
                commands) exec matrix log file "''${rest[@]}" ;;
                watch) exec matrix log file-watch "''${rest[@]}" ;;
                # One timeline: matrix log merges several kinds by date.
                all) exec matrix log file file-watch "''${rest[@]}" ;;
                *)
                  fail "unknown fct log view: $view"
                  printf 'views: commands, watch, all\n' >&2
                  exit 1
                  ;;
              esac
              ;;
            torrent) shift; exec fct-torrent "$@" ;;
            "") help_output ;;
            help) shift; help_output "$@" ;;
            --json) help_output --json ;;
            *)
              fail "unknown fct command: $1"
              help_output >&2
              exit 1
              ;;
          esac
        '';
      }))
    ];

    programs.zsh.initContent = lib.mkAfter ''
    # fct: route interactive file and download commands through the full
    # wrappers (progress, trash). Functions, so they win over the PATH shims
    # (everywhere.nix) that every other program gets. `command rm` and `\rm`
    # reach the shim (the real rm, logged); FCT_DISABLE=1 skips both.
    if [ -z "''${FCT_DISABLE:-}" ] && command -v fct-cp >/dev/null 2>&1; then
      cp()     { fct-cp "$@"; }
      mv()     { fct-mv "$@"; }
      rm()     { fct-rm "$@"; }
      curl()   { fct-curl "$@"; }
      wget()   { fct-wget "$@"; }
      aria2c() { fct-aria2c "$@"; }
      scp()    { fct-scp "$@"; }
      rsync()  { fct-rsync "$@"; }

      # Only `git clone` is wrapped; every other git subcommand goes straight
      # through, so nothing about day-to-day git changes.
      git() {
        if [ "''${1:-}" = clone ]; then
          shift
          fct-git-clone "$@"
        else
          command git "$@"
        fi
      }

      # The git shim (everywhere.nix) logs clones run by programs, and costs
      # every other git call one extra bash start. The prompt runs git several
      # times a line through `command git`, so this shell goes to the real git
      # directly: zsh's command table is looked up before PATH. Typed clones
      # still go through git() above.
      for _fct_git in ''${(f)"$(whence -ap git)"}; do
        [ -e "''${_fct_git:h}/.fct-shims" ] && continue
        hash git="$_fct_git"
        break
      done
      unset _fct_git
    fi
  '';
  };
}
