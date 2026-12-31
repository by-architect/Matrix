# Portable settings shared by project shells and independent sandboxes.
# Never copy a host home directory, Git credential helper or login file.
{ pkgs, lib, home }:
let
  git = home.programs.git.settings or { };
  tmux = home.programs.tmux or { };
  nvim = ../../home-manager/apps/nvim/config;
  plugins = builtins.fromJSON (builtins.readFile (nvim + "/lazy-lock.json"));
  darcula = pkgs.fetchFromGitHub {
    owner = "briones-gabriel";
    repo = "darcula-solid.nvim";
    rev = plugins."darcula-solid.nvim".commit;
    hash = "sha256-lH47rd6xIlArA9BwML3ZsQYOLCr4DKVeLMRcW9kFz1A=";
  };
  # Share the desktop settings directly. Load just the editing plugins
  # available offline. The sources all expose lua/ at the root, including
  # plugins that Nix otherwise installs through LuaRocks.
  nvimConfig = pkgs.writeText "init.lua" ''
    ${builtins.readFile (nvim + "/lua/config/options.lua")}
    ${builtins.readFile (nvim + "/lua/config/portable-keymap.lua")}
    vim.g.clipboard = "osc52"
    vim.opt.runtimepath:prepend("${pkgs.vimPlugins.lush-nvim.src}")
    vim.opt.runtimepath:prepend("${darcula}")
    vim.cmd.colorscheme("darcula-solid")
    vim.opt.runtimepath:prepend("${pkgs.vimPlugins.nvim-cmp.src}")
    vim.opt.runtimepath:prepend("${pkgs.vimPlugins.nvim-autopairs.src}")
    dofile("${nvim + "/lua/plugins/auto-pairs.lua"}").config()
  '';
in
{
  # Nix gives the checkout a new store hash on every rebuild. Identify a
  # pool by its location within that checkout, keeping namesakes separate.
  skillState = userHome: pool: let
    path = toString pool;
    suffix = builtins.match "/nix/store/[a-z0-9]+-(.*)" path;
    key = builtins.hashString "sha256" (if suffix == null then path else builtins.head suffix);
  in "${userHome}/.local/state/matrix/skills/${builtins.substring 0 16 key}";

  # Claude treats paths starting with // as absolute. Use the real mount
  # paths so neither agent needs permission to edit its configuration.
  claudeSkills = directories: pkgs.writeText "claude-skill-settings.json" (builtins.toJSON {
    permissions = {
      additionalDirectories = directories;
      allow = lib.concatMap (dir: [ "Read(/${dir}/**)" "Edit(/${dir}/**)" ]) directories;
    };
  });

  credentials = {
    matrix-github = {
      binary = "gh";
      keyVariable = "GH_TOKEN";
      host = "api.github.com";
      item = "key-github";
      header = "authorization";
    };
    matrix-gitlab = {
      binary = "glab";
      keyVariable = "GITLAB_TOKEN";
      host = home.programs.glab.host or "gitlab.com";
      item = "key-gitlab";
      header = "private-token";
    };
  };

  # Only the signed-in tool goes directly to its provider. A global NO_PROXY
  # for GitLab or GitHub would break ordinary web and Git requests there.
  providerLaunchers = credentials: lib.mapAttrs' (_: spec: lib.nameValuePair spec.binary ''
    #!/bin/sh
    export NO_PROXY="''${NO_PROXY:-},${spec.host}"
    export no_proxy="$NO_PROXY"
    exec /bin/${spec.binary} "$@"
  '') credentials;
  installLaunchers = launchers: lib.concatStringsSep "\n" (lib.mapAttrsToList (tool: script: ''
    if test -L bin/${tool}; then
      mkdir -p etc/openshell
      target="$(readlink bin/${tool})"
      substitute ${pkgs.writeText "openshell-${tool}" script} etc/openshell/${tool} \
        --replace-fail '/bin/${tool} ' "$target "
      chmod 755 etc/openshell/${tool}
      ln -sfn /etc/openshell/${tool} bin/${tool}
    fi
  '') launchers);

  # Merge just the supplied preferences inside the sandbox. Its own writable
  # config, including any local trust decisions, never leaves the sandbox.
  codexMerge = pkgs.runCommand "project-codex-merge.pyz" {
    nativeBuildInputs = [ pkgs.python3 ];
  } ''
    mkdir app
    cp ${../../home-manager/apps/codex/merge-config.py} app/__main__.py
    cp -r ${pkgs.python3Packages.tomli-w}/${pkgs.python3.sitePackages}/tomli_w app/
    python3 -m zipapp app -o "$out"
  '';

  gitConfig = withDelta: pkgs.writeText "gitconfig" (lib.generators.toGitINI (
    builtins.intersectAttrs { init = null; push = null; submodule = null; } git
    // { user = builtins.intersectAttrs { name = null; email = null; } (git.user or { }); }
    // lib.optionalAttrs withDelta { core.pager = "delta"; }
  ));
  inherit nvimConfig;
  # A Codex-only image may have no editor on PATH.
  codexEditor = pkgs.writeShellScript "codex-nvim" ''
    exec ${lib.getExe pkgs.neovim} -u ${nvimConfig} -i NONE "$@"
  '';
  glabConfig = ../../home-manager/apps/glab/preferences.yml;
  # The mail-fetch archive can be mounted read-only. Keep the search
  # database in the sandbox and leave message names and flags alone.
  notmuchConfig = mailRoot: pkgs.writeText "notmuch-config" ''
    [database]
    path=/sandbox/.local/share/notmuch/default
    mail_root=${mailRoot}
    [maildir]
    synchronize_flags=false
    [new]
    tags=
  '';
  notmuchLauncher = ''
    #!/bin/sh
    case "$1" in
      search|show|count|address) /bin/notmuch new --quiet || exit $? ;;
    esac
    exec /bin/notmuch "$@"
  '';
  # Match the portable Neovim options and share Vim's clipboard shortcuts.
  vimConfig = pkgs.writeText "vimrc" ''
    set nocompatible
    let g:netrw_banner = 0
    set number relativenumber nowrap
    set tabstop=4 softtabstop=4 shiftwidth=4 expandtab autoindent smartindent
    set noswapfile nobackup noundofile
    set incsearch ignorecase smartcase hlsearch
    set termguicolors background=dark signcolumn=yes
    set splitright splitbelow mouse=a
    let mapleader = " "
    nnoremap <C-d> <C-d>zz
    nnoremap <C-u> <C-u>zz
    nnoremap n nzzzv
    nnoremap N Nzzzv
    vnoremap < <gv
    vnoremap > >gv
    vnoremap J :m '>+1<CR>gv=gv
    vnoremap K :m '<-2<CR>gv=gv
    xnoremap <leader>p "_dP
    vnoremap p "_dp
    noremap <leader>d "_d
    nnoremap <silent> <Esc> :nohlsearch<CR>
    nnoremap Q <nop>
    nnoremap <leader>o <C-w>v
    nnoremap <leader>b <C-w>s
    ${builtins.readFile ../../home-manager/apps/vim/clipboard.vim}
  '';
  tmuxConfig = if !(tmux ? sharedConfig) then null else pkgs.writeText "tmux.conf" (with tmux; ''
    set -g default-terminal "${terminal}"
    set -g base-index ${toString baseIndex}
    setw -g pane-base-index ${toString baseIndex}
    set -g status-keys ${keyMode}
    set -g mode-keys ${keyMode}
    set -g mouse ${if mouse then "on" else "off"}
    setw -g aggressive-resize ${if aggressiveResize then "on" else "off"}
    setw -g clock-mode-style ${if clock24 then "24" else "12"}
    unbind C-b
    set -g prefix ${prefix}
    bind ${prefix} send-prefix
    set -s escape-time ${toString escapeTime}
    ${lib.optionalString disableConfirmationPrompt ''
      bind-key & kill-window
      bind-key x kill-pane
    ''}
    ${sharedConfig}
  '');
}
