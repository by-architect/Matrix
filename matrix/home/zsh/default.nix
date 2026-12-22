# zsh — the shell, with this repo's prompt, aliases and small commands.
#
# How it works:
#   1. Sets up zsh with oh-my-zsh (theme "strug"), autosuggestions, syntax
#      highlighting and vi mode.
#   2. ls, l, la, ll and lt all run `lx`, which lists newest first and can
#      look inside archives and torrents (list-script.nix).
#   3. Adds `gt` (git shortcuts), `cdc`/`cdp` (copy or go to a path), nx-*
#      rebuild aliases (nx-rebuild-<phone> for each phone in hosts/, from the
#      main checkout like nx-rebuild-main; nx-rebuild-<machine> for each other
#      machine: built here and applied there when its disks are in the repo,
#      like osiris's, else its nx-rebuild-main in a tmux session there), and
#      an ssh-<host> alias for every other machine. Only for the machines this
#      one may reach (matrix.machine.access in its host file). Every nx-rebuild-*
#      fetches the vault first (nx-vault pull, matrix/system/nx-vault).
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/zsh ];
# Settings:    machines (the ssh-<host> aliases), in the host file from the vault
{ config, pkgs, lib, hostName, osConfig ? { }, ... }:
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

  # Every machine the host file names (programs.zsh.machines, from the vault), the phone included (not a
  # NixOS machine, but it takes SSH all the same): its name, user and port.
  allConfigs = map
    (name:
      let
        deviceConfig = cfg.machines.${name};
      in
      {
        inherit (deviceConfig) hostName ssh;
        userName = deviceConfig.user.name;
        # What it runs (matrix.machine.system in its host file): "nixos", "android" or "nix".
        system = ((import ../../helpers/machines.nix { }).${deviceConfig.hostName} or { system = "nixos"; }).system;
        public = deviceConfig.public or false;
        # The port its adb listens on over the tailnet, when its data names
        # one (adb.port: the Samsung): its config is applied through it.
        adbPort = deviceConfig.adb.port or null;
      })
    (builtins.attrNames cfg.machines);

  # Use the hostname parameter passed to this module
  currentHostname = hostName;

  # The other machines this one may reach (matrix.machine.access in its host file;
  # one on the open internet when this one's group reaches all):
  # a machine gets no ssh-<host> or nx-rebuild-<host> for one it may not
  # reach, so a test phone gets none of the main machines'.
  net = (import ../../helpers/network-helper.nix { }).forHost hostName;
  otherConfigs = builtins.filter
    (config:
      config.hostName != currentHostname && net.canReach currentHostname config.hostName
    )
    allConfigs;

  # Generate SSH aliases for other devices
  sshAliases = lib.concatStringsSep "\n      " (map
    (config:
      "alias ssh-${config.hostName}='ssh -p ${toString config.ssh.port} ${config.userName}@${config.ssh.ip}'"
    )
    otherConfigs);

  # Use the same source as the timer, even before its first run. A checkout
  # without a git-sync entry keeps its own upstream.
  mainRepo = lib.findFirst
    (repo: repo.path == cfg.mainCheckout && repo.branch != "")
    null (config.services.git-sync.repos or [ ]);
  nxPullMain = ''
    _nx_pull_main() {
      local repo=${lib.escapeShellArg cfg.mainCheckout}
      ${if mainRepo == null then ''
      git -C "$repo" -c submodule.recurse=false pull --ff-only
      '' else ''
      local url=${lib.escapeShellArg mainRepo.url} branch=${lib.escapeShellArg mainRepo.branch}
      if [ ! -e "$repo" ]; then
        git clone --branch "$branch" -- "$url" "$repo"
        return
      fi
      if [ ! -e "$repo/.git" ] || [ "$(git -C "$repo" branch --show-current)" != "$branch" ]; then
        echo "Expected a checkout of $branch at $repo. Check that folder before rebuilding." >&2
        return 1
      fi
      git -C "$repo" -c submodule.recurse=false pull --ff-only "$url" "$branch"
      ''}
    }
  '';

  # _nx_vault: every build fetches the vault's items first (nx-vault pull,
  # matrix/system/nx-vault), for the modules and hosts that read them
  # (matrix/helpers/vault.nix). The first time on a machine it asks for
  # the vault's address, email and master password. It fetches with the
  # checkout's own nx-vault program, read out of its vault-script.nix
  # (<checkout>, the first argument, default here), so the copy has the form
  # that checkout reads. Where nx-vault is not installed yet (a machine first
  # built before it, like mjolnir), that program runs in a Python with its
  # libraries from the nixpkgs the checkout's flake.lock pins; where there is
  # no checkout's program either (a phone building itself), the build goes on
  # without a copy.
  nxVault = ''
    _nx_vault() {
      local repo="''${1:-.}" script tool rc
      script="$repo/matrix/system/nx-vault/vault-script.nix"
      if ! command -v nx-vault >/dev/null 2>&1; then
        if [ ! -f "$script" ] || [ ! -f "$repo/flake.lock" ]; then
          echo "nx-vault is not installed here: building without a copy of the vault." >&2
          return 0
        fi
        echo "nx-vault is not installed here yet: fetching the vault with the checkout's, once." >&2
        tool="$(mktemp --suffix=.py)" || return
        nix-instantiate --store dummy:// --eval --strict --raw --argstr file "$(realpath "$script")" \
          -E '{ file }: import (/. + file) { }' > "$tool" \
          && nix --extra-experimental-features 'nix-command flakes' shell --impure --expr "
            let rev = (builtins.fromJSON (builtins.readFile \"$(realpath "$repo/flake.lock")\")).nodes.nixpkgs.locked.rev;
            in (builtins.getFlake \"github:NixOS/nixpkgs/\''${rev}\").legacyPackages.\''${builtins.currentSystem}.python3.withPackages
              (ps: [ ps.cryptography ps.argon2-cffi ])" --command python3 -I "$tool" pull
        rc=$?
        rm -f "$tool"
        return $rc
      fi
      if [ ! -f "$script" ]; then
        nx-vault pull
        return
      fi
      tool="$(mktemp --suffix=.py)" || return
      if nix-instantiate --store dummy:// --eval --strict --raw --argstr file "$(realpath "$script")" \
          -E '{ file }: import (/. + file) { }' > "$tool"; then
        NX_VAULT_TOOL="$tool" nx-vault pull
      else
        echo "could not read the checkout's nx-vault ($script): fetching with the installed one" >&2
        nx-vault pull
      fi
      rc=$?
      rm -f "$tool"
      return $rc
    }
  '';

  # Update the inputs in the same checkout we build. Leave commits to the user.
  nxRebuildMain = ''
    _nx_switch_main() {
      _nx_vault '${cfg.mainCheckout}' || return
      sudo nixos-rebuild switch --flake '${cfg.mainCheckout}#${hostName}' --impure
    }

    nx-rebuild-main() {
      _nx_pull_main && _nx_switch_main
    }

    nx-update() {
      _nx_pull_main || return
      nix flake update --flake '${cfg.mainCheckout}' || return
      _nx_switch_main
    }
  '';

  # nx-rebuild-<phone>: one for every phone in hosts/ (a folder with a
  # default.nix whose matrix.machine.system is "android", configured by
  # Nixup) that this machine may reach, and itself on a phone, from the main
  # checkout, pulled first like nx-rebuild-main. nixup-rebuild builds it on
  # this machine and applies it on the phone: through `ssh <phone>` (Nixup's
  # sshd, then su), or for a phone whose vault note names its adb port (the
  # Samsung) through adb over the tailnet (adb:<ssh.ip>:<adb.port>), or the
  # target given, like adb (the cable) or adb:<serial>.
  phones = builtins.filter
    (device: device.system == "android"
      && (device.hostName == currentHostname || net.canReach currentHostname device.hostName)
      && builtins.pathExists (../../../hosts + "/${device.hostName}/default.nix"))
    allConfigs;
  phoneTarget = device:
    if device.adbPort == null then device.hostName else "adb:${device.ssh.ip}:${toString device.adbPort}";
  nxRebuildPhones = lib.concatMapStrings (device: ''
    nx-rebuild-${device.hostName}() {
      _nx_pull_main || return
      _nx_vault '${cfg.mainCheckout}' || return
      nix run '${cfg.mainCheckout}#nixup-rebuild' -- switch --flake '${cfg.mainCheckout}#${device.hostName}' --target-host "''${1:-${phoneTarget device}}"
    }
  '') phones;

  # A machine whose host file imports /etc/nixos/hardware-configuration.nix
  # takes its disks from the machine the build runs on: built anywhere else it
  # would get that machine's disks and no longer boot. So only the others
  # (their disks in the repo, like osiris's disk.nix) are built here.
  hostFile = name: ../../../hosts + "/${name}/default.nix";
  ownDisks = name: lib.hasInfix "/etc/nixos/hardware-configuration.nix" (builtins.readFile (hostFile name));

  # nx-rebuild-<machine> for a machine whose disks are in the repo: built on
  # this machine, from the main checkout (pulled first, like nx-rebuild-main),
  # and applied there over SSH (nixos-rebuild --target-host), so a small
  # server never builds anything itself (osiris, 2 GB, runs out of memory).
  # As root on a public machine ("public": true: root may log in with a key,
  # as for publish-server-release.sh); as the user, with sudo's password
  # asked, on the others. `nx-rebuild-<machine> boot|test|dry-activate` does
  # that instead of switch.
  thisIsPublic = builtins.any (device: device.hostName == currentHostname && device.public) allConfigs;
  pushDevices = lib.optionals (!thisIsPublic) (builtins.filter
    (device: device.system != "android" && builtins.pathExists (hostFile device.hostName)
      && !ownDisks device.hostName)
    otherConfigs);
  nxRebuildPush = lib.optionalString (pushDevices != [ ]) (''
    _nx_rebuild_push() {
      local name="$1" port="$2" dest="$3" sudo="$4" action="''${5:-switch}"
      local -a extra
      extra=()
      case "$action" in
        switch | boot | test | dry-activate) ;;
        *) echo "nx-rebuild-$name [switch|boot|test|dry-activate]: built here, applied on $name." >&2; return 2 ;;
      esac
      _nx_pull_main || return
      _nx_vault '${cfg.mainCheckout}' || return
      [ "$sudo" = 1 ] && extra=(--sudo --ask-sudo-password)
      echo "Building $name here, from ${cfg.mainCheckout}, then $action on $dest."
      NIX_SSHOPTS="-p $port -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new" \
        nixos-rebuild "$action" --flake '${cfg.mainCheckout}#'"$name" --impure --target-host "$dest" "''${extra[@]}"
    }
  '' + lib.concatMapStrings (device: ''
    nx-rebuild-${device.hostName}() { _nx_rebuild_push ${device.hostName} ${toString device.ssh.port} '${if device.public then "root" else device.userName}@${device.ssh.ip}' ${if device.public then "0" else "1"} "$@"; }
  '') pushDevices);

  # nx-rebuild-<machine> for every other NixOS machine that takes its disks
  # from itself (the phones have their own above, the machines built here
  # just above). Over SSH it opens a tmux session on that
  # machine named build-<date>-<time>, runs that machine's own nx-rebuild-main
  # in it (its main checkout in its home folder), and attaches you to it, so
  # you can type sudo's password and watch. Closing the window or detaching
  # leaves the build running. A build that succeeds closes its session and
  # brings you back here (detach-on-destroy is turned on for it: the tmux
  # config would switch you to another session there); one that fails leaves
  # it, zsh waiting under the error, for a look. Back here, it says which of
  # the two it was, or that the build is still going. A build already going
  # there (a build-* session running something, or any nixos-rebuild) only
  # gets a warning, never a second build.
  # Public machines ("public": true, like osiris) are left out both ways:
  # they are built elsewhere (above) and no other machine lets them log in.
  remoteDevices = lib.optionals (!thisIsPublic) (builtins.filter
    (device: device.system != "android" && !device.public
      && builtins.pathExists (hostFile device.hostName) && ownDisks device.hostName)
    otherConfigs);
  nxRebuildRemote = lib.optionalString (remoteDevices != [ ]) (''
    _nx_rebuild_remote() {
      local name="$1" port="$2" dest="$3" session busy rc state
      session="build-$(date +%Y-%m-%d-%H-%M-%S)"
      # Exit 3: build-* sessions running something (printed), 4: a
      # nixos-rebuild outside them, 5: no nx-rebuild-main, 6: no tmux.
      busy="$(ssh -p "$port" "$dest" sh -s -- "$session" <<'NX_REMOTE_EOF'
    command -v tmux >/dev/null 2>&1 || exit 6
    zsh -ic 'whence -w nx-rebuild-main' </dev/null >/dev/null 2>&1 || exit 5
    busy="$(tmux list-panes -a -F '#{session_name} #{pane_current_command}' 2>/dev/null \
      | awk '$1 ~ /^build-/ && $2 !~ /^-?(zsh|bash|sh)$/ { print $1 }' | sort -u)"
    [ -z "$busy" ] || { printf '%s\n' "$busy"; exit 3; }
    pgrep -f nixos-rebuild >/dev/null 2>&1 && exit 4
    tmux new-session -d -s "$1" -c "$HOME" \
      && tmux set-option -t "$1" detach-on-destroy on >/dev/null \
      && tmux send-keys -t "$1" 'nx-rebuild-main && exit' Enter
    NX_REMOTE_EOF
    )"
      rc=$?
      case $rc in
        0) ;;
        3)
          busy="''${busy%%$'\n'*}"
          echo "A build is already running on $name, in tmux session $busy." >&2
          if read -q "?Watch it? [y/N] "; then
            echo
            ssh -t -p "$port" "$dest" tmux attach -t "$busy"
          else
            echo
            echo "Watch it later: ssh -t -p $port $dest tmux attach -t $busy" >&2
          fi
          return 1
          ;;
        4) echo "A nixos-rebuild is already running on $name (outside tmux). Wait for it to finish." >&2; return 1 ;;
        5) echo "$name has no nx-rebuild-main (its zsh has no main checkout set)." >&2; return 1 ;;
        6) echo "$name has no tmux." >&2; return 1 ;;
        *) echo "Could not start the build on $name (exit $rc)." >&2; return 1 ;;
      esac
      echo "Building $name in tmux session $session there. Closing this or detaching leaves it running."
      ssh -t -p "$port" "$dest" tmux attach -t "$session"
      # Back here: the session is gone when the build succeeded; zsh waits in
      # it when it failed, and anything else is the build still going.
      state="$(ssh -p "$port" "$dest" sh -s -- "$session" <<'NX_REMOTE_EOF'
    tmux list-panes -t "$1" -F '#{pane_current_command}' 2>/dev/null || echo closed
    NX_REMOTE_EOF
    )"
      case "''${state%%$'\n'*}" in
        closed) echo "$name is rebuilt; its tmux session has closed." ;;
        "") echo "Could not reach $name to see how the build went: ssh -t -p $port $dest tmux attach -t $session" >&2; return 1 ;;
        zsh | -zsh | bash | -bash | sh | -sh)
          echo "The build on $name failed. Its tmux session stays: ssh -t -p $port $dest tmux attach -t $session" >&2
          return 1
          ;;
        *) echo "Still building on $name. Watch it again: ssh -t -p $port $dest tmux attach -t $session" ;;
      esac
    }
  '' + lib.concatMapStrings (device: ''
    nx-rebuild-${device.hostName}() { _nx_rebuild_remote ${device.hostName} ${toString device.ssh.port} '${device.userName}@${device.ssh.ip}'; }
  '') remoteDevices);
in
{
  imports = [ ../../../modules/home-manager/projects.nix ];   # home.projectsDirectory
  options.programs.zsh.machines = lib.mkOption {
    type = lib.types.attrsOf lib.types.anything;
    default = { };
    example = lib.literalExpression "import ../../matrix/helpers/host-data.nix { }";
    description = ''
      Every machine, by name, as matrix/helpers/host-data.nix gives them from
      the vault (hostName, user.name, ssh.ip, ssh.port, public, adb.port):
      ssh-<machine> and nx-rebuild-<machine> are made for the ones this
      machine may reach. Set it in the host file; empty (the default) makes
      none.
    '';
  };

  options.programs.zsh.mainCheckout = lib.mkOption {
    type = lib.types.str;
    default = "${config.home.homeDirectory}/Matrix";
    defaultText = lib.literalExpression ''"''${config.home.homeDirectory}/Matrix"'';
    example = "/home/riley/Matrix";
    description = ''
      Path of this host's checkout of the repository's main branch.

      nx-rebuild-main, nx-update and the phone and server builds pull
      this checkout (fast-forward only), then build from it. A matching
      git-sync entry with a branch supplies the clone and pull source.
      An empty path leaves those commands out.
    '';
  };


  config = {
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
        nx-clean = "sudo nix-env --delete-generations +5 --profile /nix/var/nix/profiles/system && sudo nix-collect-garbage -d && nix-collect-garbage -d";
        nx-gen = "sudo nix-env --list-generations --profile /nix/var/nix/profiles/system";
        nx-rebuild-here = "_nx_vault && sudo nixos-rebuild switch --flake '.#${hostName}' --impure";
        sl-cp-here-from-trash = "cp -rf $(fd . ~/.local/share/Trash | fzf) ./";
        nx-lock-screen = "hyprctl --instance 0 \'keyword misc:allow_session_lock_restore 1\' && hyprctl --instance 0 \'dispatch exec hyprlock\'";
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
        # attach, and that itself races against Hyprland/systemd's own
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

        # Clear on shell start
        clear

        # Fix tab completion for ls alias
        compdef _path_files ls

        # _nx_vault, which every nx-rebuild-* and nx-update runs first
        ${nxVault}
        # nx-rebuild-main and the phones' nx-rebuild-<phone> (hosts/<phone>,
        # matrix.machine.system = "android"), both from the main checkout
        ${lib.optionalString (cfg.mainCheckout != "") (nxPullMain + nxRebuildMain + nxRebuildPhones + nxRebuildPush)}
        # The other machines' nx-rebuild-<machine>: built here and applied
        # there (just above) when their disks are in the repo, else in a tmux
        # session there
        ${nxRebuildRemote}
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

        # PATH exports
        export PATH="$HOME/.local/bin/:$PATH"
        export PATH="${config.home.projectsDirectory}/Common/scripts:$PATH"
      '';
    };

  };
}
