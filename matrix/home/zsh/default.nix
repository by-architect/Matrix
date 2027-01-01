# zsh — the shell, with this repo's prompt, aliases and small commands.
#
# How it works:
#   1. Sets up zsh with oh-my-zsh (theme "strug"), autosuggestions, syntax
#      highlighting and vi mode.
#   2. ls, l, la, ll and lt all run `lx`, which lists newest first and can
#      look inside archives and torrents (list-script.nix).
#   3. Adds gt (git shortcuts), cdc/cdp (copy or go to a path) and an
#      ssh-<host> alias for each other machine this one may reach.
#      System builds live in matrix/system/matrix.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/zsh ];
# Settings:    machines (the ssh-<host> aliases), in the host file from the vault
{ config, pkgs, lib, hostName, ... }:
let
  cfg = config.programs.zsh;
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };

  # gt is a zsh function, not an mkApp program, so its help text is rendered
  # at build time with printer-helper.renderHelp.
  gtHelp = {
    name = "gt";
    description = "git shortcuts";
    usage = "gt <command> [args]";
    help = [
      {
        section = "Commands";
        items = [
          { action = "l"; desc = "Log, oneline with graph"; }
          { action = "d"; desc = "Diff the working tree against the last commit"; }
          { action = "p"; desc = "Pull"; }
          { action = "c <message>"; desc = "git add . && git commit -m <message>"; }
          { action = "b <branch>"; desc = "Create and check out a new branch"; }
          { action = "pp <branch>"; desc = "Pull <branch>, then push the current branch into it"; }
        ];
      }
      {
        section = "Local branches";
        items = [
          { action = "local delete <branch>"; desc = "Delete a local branch"; }
          { action = "local rename [<old>] <new>"; desc = "Rename a local branch; old defaults to current, pushes the rename if it has an upstream"; }
        ];
      }
      {
        section = "Remote branches";
        items = [
          { action = "remote delete <branch>"; desc = "Delete a branch on origin"; }
          { action = "remote rename [<old>] <new>"; desc = "Rename a branch on origin; old defaults to current"; }
        ];
      }
    ];
  };

  # `gt <command> -h` gets a screen of its own: the lines of gtHelp that begin
  # with that command, rendered at build time like the whole screen. One
  # case branch per command word, each printing its screen from a heredoc;
  # the terminator ends up at column 0, where a heredoc needs it.
  gtItems = lib.concatMap
    (section: map (item: item // { inherit (section) section; }) section.items)
    gtHelp.help;
  gtWord = item: builtins.head (lib.splitString " " item.action);
  gtHelpFor = word:
    let
      items = lib.filter (item: gtWord item == word) gtItems;
      one = builtins.length items == 1;
    in
    printer.renderHelp {
      name = "gt ${word}";
      description = if one then (builtins.head items).desc else (builtins.head items).section;
      usage = lib.concatMapStringsSep "\n       " (item: "gt ${item.action}") items;
      help = lib.optional (!one) {
        section = "Commands";
        items = map (item: { inherit (item) action desc; }) items;
      };
    };
  gtHelpCases = lib.concatMapStrings
    (word: ''
      ${word})
        cat <<'GT_HELP_EOF'
      ${gtHelpFor word}
      GT_HELP_EOF
        ;;
    '')
    (lib.unique (map gtWord gtItems));

  # lx is a real program, not a zsh function: it needs no shell state, and
  # mkApp checks the script with shellcheck at build time.
  lx = printer.mkApp {
    name = "lx";
    description = "list directories, archives and torrents, newest first";
    usage = "lx <mode> [depth] [eza flags] [target...]";
    help = [
      {
        section = "Modes (what the aliases pass)";
        items = [
          { action = "grid"; desc = "Names only, no hidden entries — ls"; }
          { action = "long"; desc = "Long form with git status — l"; }
          { action = "grid-all"; desc = "Names only, hidden included — la"; }
          { action = "long-all"; desc = "Long form, hidden included — ll"; }
          { action = "tree [depth]"; desc = "Tree, default 1 level, 0 for unlimited — lt"; }
        ];
      }
      {
        section = "Targets";
        items = [
          { action = "<path>"; desc = "Listed with eza, sorted by mtime newest first"; }
          { action = "<archive>"; desc = "Listed from its index with 7z, nothing unpacked"; }
          { action = "<file.torrent>"; desc = "The torrent's file list, no download started"; }
          { action = "magnet:?xt=…"; desc = "Metadata fetched from the swarm, then its file list"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "-s / --sort"; desc = "Your own sort wins; newest-first is only the default"; }
          { action = "LX_MAGNET_TIMEOUT"; desc = "Seconds to wait for magnet metadata (default 60)"; }
          { action = "LX_TRACKERS"; desc = "Trackers asked alongside DHT for magnets"; }
        ];
      }
    ];
    runtimeInputs = with pkgs; [ eza p7zip aria2 gawk findutils ];
    text = import ./list-script.nix { };
  };

  # Include phones and public machines only where the host's access allows it.
  net = (import ../../helpers/network-helper.nix { }).forHost hostName;
  otherConfigs = lib.filter (device: net.canReach hostName device.hostName)
    (lib.attrValues cfg.machines);
  sshAliases = lib.concatMapStringsSep "\n" (device:
    "alias ssh-${device.hostName}='ssh -p ${toString device.ssh.port} ${device.user.name}@${device.ssh.ip}'"
  ) otherConfigs;
in
{
  imports = [
    ../../../modules/home-manager/projects.nix
    ../../../modules/home-manager/theme
  ];
  options.programs.zsh.machines = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = lib.literalExpression "import ../../matrix/helpers/host-data.nix { }";
    description = ''
      Machines used for ssh-<machine> shortcuts. Usually supplied by
      matrix/helpers/host-data.nix in the host configuration. Each reachable
      machine needs hostName, user.name, ssh.ip and ssh.port.
    '';
  };

  config = {
    programs.matrix-theme.templates."zsh.zsh" = ./theme.zsh;

    # Install packages
    home.packages = [ lx ] ++ (with pkgs; [
      tree
      fzf
      eza
      p7zip
      aria2
      git
      zsh
      unzip
      curl
      wget
      oh-my-zsh
      zsh-autosuggestions
      zsh-syntax-highlighting
      zsh-vi-mode
    ]);

    programs.zsh = {
      enable = true;
      dotDir = "${config.xdg.configHome}/zsh";
      enableCompletion = true;
      autosuggestion.enable = true;
      syntaxHighlighting.enable = true;

      shellAliases = {
        # Every listing goes through lx. Aliases, not a program named ls, so
        # scripts still get the normal coreutils ls.
        ls = "lx grid";
        l = "lx long";
        la = "lx grid-all";
        ll = "lx long-all";
        lt = "lx tree";
        nx-gen = "sudo nix-env --list-generations --profile /nix/var/nix/profiles/system";
        sl-cp-here-from-trash = "cp -rf $(fd . ~/.local/share/Trash | fzf) ./";
        nx-lock-screen = "dms ipc call lock lock";
      };

      oh-my-zsh = {
        enable = true;
        plugins = [
          "z"
          "extract"
          "git"
          "dnf"
          "npm"
          "node"
          "command-not-found"
          "sudo"
          "colored-man-pages"
          "copyfile"
          "copypath"
          "copybuffer"
          "dirhistory"
          "history"
          "docker"
          "docker-compose"
          "kubectl"
          "helm"
          "terraform"
          "ansible"
          "aws"
          "gcloud"
          "history-substring-search"
        ];
        theme = "strug";
        custom = "$HOME/.oh-my-zsh/custom";
      };

      initContent = ''
        # Fix stale/missing WAYLAND_DISPLAY, most commonly seen inside tmux
        # panes: tmux's update-environment only syncs into brand-new panes on
        # attach, and that itself races against Niri/systemd's own
        # import-environment step at login, so it can't be relied on alone.
        # On every new shell, check the socket the current value points to
        # actually exists, and if not, pick it up fresh from XDG_RUNTIME_DIR.
        # (N): no socket at all (a server, an SSH login) is an empty list. A
        # bare pattern that matches nothing is an error in zsh, and it stops
        # the rest of this file, every alias included.
        if [ -z "$WAYLAND_DISPLAY" ] || [ ! -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; then
          for _wd_sock in "$XDG_RUNTIME_DIR"/wayland-*(N); do
            case "$_wd_sock" in
              *.lock) continue ;;
            esac
            [ -S "$_wd_sock" ] && export WAYLAND_DISPLAY=$(basename "$_wd_sock")
          done
          unset _wd_sock
        fi

        # zsh-vi-mode
        source ${pkgs.zsh-vi-mode}/share/zsh-vi-mode/zsh-vi-mode.plugin.zsh

        # Enable better completion
        autoload -Uz compinit
        compinit

        # Case insensitive completion
        zstyle ':completion:*' matcher-list 'm:{a-z}={A-Za-z}'

        # Colored completion (different colors for dirs/files/etc)
        zstyle ':completion:*' list-colors "''${(s.:.)LS_COLORS}"

        # Enable menu selection for completion
        zstyle ':completion:*' menu select

        # Auto-suggestions configuration
        ZSH_AUTOSUGGEST_STRATEGY=(history completion)
        ZSH_AUTOSUGGEST_HIGHLIGHT_STYLE="fg=8"

        # History settings
        unsetopt share_history
        unsetopt inc_append_history
        setopt append_history
        HISTFILE=~/.zsh_history
        HISTSIZE=10000
        SAVEHIST=10000
        setopt appendhistory

        # Set-up FZF key bindings (CTRL R for fuzzy history finder)
        source <(fzf --zsh)

        # Keep scrollback and unfinished input when Alt+0 reloads this file.
        [[ -n ''${_matrix_reloading:-} ]] || clear

        # Fix tab completion for ls alias
        compdef _path_files ls

        # SSH aliases (dynamically generated for other devices)
        ${sshAliases}

        # gt: single entrypoint for git shortcuts. The command list lives in
        # gtHelp at the top of this file, so it is not also written out here
        # where it would drift.
        _gt_help() {
          cat <<'GT_HELP_EOF'
  ${printer.renderHelp gtHelp}
  GT_HELP_EOF
        }

        # One command's screen; the whole one for anything else.
        _gt_help_for() {
          case "$1" in
  ${gtHelpCases}
            *) _gt_help ;;
          esac
        }

        _gt_pp() {
          local branch="$1"
          if [ -z "$branch" ]; then
            echo "Usage: gt pp <branch>"
            return 1
          fi
          git pull origin "$branch" && git push origin "$(git branch --show-current):$branch"
        }

        _gt_commit() {
          if [ -z "$1" ]; then
            echo "Usage: gt c <message>"
            return 1
          fi
          git add . && git commit -m "$*"
        }

        _gt_branch_create() {
          if [ -z "$1" ]; then
            echo "Usage: gt b <branch>"
            return 1
          fi
          git checkout -b "$1"
        }

        _gt_local_delete() {
          if [ -z "$1" ]; then
            echo "Usage: gt local delete <branch>"
            return 1
          fi
          git branch -d "$1"
        }

        _gt_remote_delete() {
          if [ -z "$1" ]; then
            echo "Usage: gt remote delete <branch>"
            return 1
          fi
          git push origin --delete "$1"
        }

        _gt_local_rename() {
          local old new had_upstream=0
          if [ $# -eq 1 ]; then
            old="$(git branch --show-current)"
            new="$1"
          elif [ $# -eq 2 ]; then
            old="$1"
            new="$2"
          else
            echo "Usage: gt local rename [<old>] <new>"
            return 1
          fi
          git rev-parse --abbrev-ref --symbolic-full-name "$old@{upstream}" >/dev/null 2>&1 && had_upstream=1
          git branch -m "$old" "$new" || return 1
          if [ "$had_upstream" -eq 1 ]; then
            git push origin "$new" && git push origin --delete "$old"
            git branch --set-upstream-to="origin/$new" "$new"
          fi
        }

        _gt_remote_rename() {
          local old new
          if [ $# -eq 1 ]; then
            old="$(git branch --show-current)"
            new="$1"
          elif [ $# -eq 2 ]; then
            old="$1"
            new="$2"
          else
            echo "Usage: gt remote rename [<old>] <new>"
            return 1
          fi
          git fetch origin >/dev/null 2>&1
          if ! git show-ref --verify --quiet "refs/remotes/origin/$old"; then
            echo "origin/$old not found" >&2
            return 1
          fi
          git push origin "origin/$old:refs/heads/$new" && git push origin --delete "$old"
          if [ "$(git branch --show-current)" = "$new" ]; then
            git branch --set-upstream-to="origin/$new" "$new"
          fi
        }

        gt() {
          local cmd="$1" arg
          # -h anywhere explains the command instead of running it: `gt c -h`
          # used to commit everything with the message "-h".
          for arg in "$@"; do
            case "$arg" in
              -h|--help) _gt_help_for "$cmd"; return 0 ;;
            esac
          done
          case "$cmd" in
            "")
              _gt_help
              ;;
            l)
              git log --oneline --decorate --graph
              ;;
            d)
              git diff
              ;;
            p)
              git pull
              ;;
            c)
              shift
              _gt_commit "$@"
              ;;
            b)
              shift
              _gt_branch_create "$@"
              ;;
            pp)
              shift
              _gt_pp "$@"
              ;;
            # Groups: given nothing, they show their own screen.
            local)
              shift
              local sub="''${1:-}"
              [ $# -eq 0 ] || shift
              case "$sub" in
                "") _gt_help_for local ;;
                delete) _gt_local_delete "$@" ;;
                rename) _gt_local_rename "$@" ;;
                *) echo "Unknown gt local command: $sub"; _gt_help_for local; return 1 ;;
              esac
              ;;
            remote)
              shift
              local sub="''${1:-}"
              [ $# -eq 0 ] || shift
              case "$sub" in
                "") _gt_help_for remote ;;
                delete) _gt_remote_delete "$@" ;;
                rename) _gt_remote_rename "$@" ;;
                *) echo "Unknown gt remote command: $sub"; _gt_help_for remote; return 1 ;;
              esac
              ;;
            help)
              _gt_help_for "''${2:-}"
              ;;
            *)
              echo "Unknown gt command: $cmd"
              _gt_help
              return 1
              ;;
          esac
        }

        # Copy current directory path to clipboard
        cdc() {
          pwd -P | tr -d '\n' | wl-copy
        }

        # cd to the path currently in the clipboard
        cdp() {
          local target
          target="$(wl-paste)"
          cd -- "$target"
        }

        # Keep these entries first without duplicating them on every reload.
        typeset -gU path
        path=( "${config.home.projectsDirectory}/Common/scripts" "$HOME/.local/bin/" $path )

        # Save strug once per .zshrc load. A theme switch only rereads this
        # small file, without restarting plugins or clearing scrollback.
        typeset -g _matrix_strug_prompt="$PROMPT" _matrix_strug_rprompt="$RPROMPT"
        _matrix_theme_prompt() {
          local file=${lib.escapeShellArg "${config.xdg.configHome}/matrix/theme/current/zsh.zsh"}
          if [[ -r $file && ''${file:A} != "$_matrix_loaded_theme" ]]; then
            _matrix_loaded_theme=''${file:A}
            source "$file"
          fi
        }
        _matrix_loaded_theme=
        autoload -Uz add-zsh-hook
        add-zsh-hook precmd _matrix_theme_prompt
        _matrix_theme_prompt

        ${builtins.readFile ./tmux-reload.zsh}
      '';
    };

  };
}
