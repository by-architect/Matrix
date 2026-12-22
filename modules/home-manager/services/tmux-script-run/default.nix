# tmux-script-run — Alt+m runs a script from the current project.
#
# How it works:
#   1. Alt+m (a tmux key bind) saves the pane's folder to a small file, then
#      opens a popup running `tmux-script-run`.
#   2. It finds the project from that folder
#      (~/Projects/<project>/branches*/<branch>).
#   3. You pick an executable from ~/Projects/<project>/scripts/ with fzf,
#      and it runs in the popup, inside scripts/.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/services/tmux-script-run ];
{ config, pkgs, lib, osConfig ? { }, ... }:
let
  # Where the projects live on this machine (home.projectsDirectory).
  projects = config.home.projectsDirectory;
  cfg = config.services.tmux-script-run;

  # Saves the pane's folder for the popup: a popup's shell cannot reliably ask
  # tmux which pane opened it. Its own file, so it never races tmux-branch-open.
  handoffScript = pkgs.writeShellApplication {
    name = "tmux-script-run-prepare";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      dir="''${XDG_RUNTIME_DIR:-/tmp}/matrix/tmux-script-run"
      mkdir -p "$dir"
      printf '%s\n' "$1" > "$dir/current"
    '';
  };

  # The popup Alt+m opens. The script runs between `set +e` and `set -e`, so
  # a failing script cannot end this wrapper before its exit code is shown
  # (-E closes the popup the moment this exits).
  runScript = pkgs.writeShellApplication {
    name = "tmux-script-run";
    runtimeInputs = [ pkgs.git pkgs.fzf pkgs.findutils pkgs.gnused pkgs.coreutils ];
    text = ''
      HANDOFF="''${XDG_RUNTIME_DIR:-/tmp}/matrix/tmux-script-run/current"
      if [ ! -f "$HANDOFF" ]; then
        echo "tmux-script-run: no $HANDOFF - launch this via tmux's Alt+m bind, not directly" >&2
        exit 1
      fi
      IFS= read -r pane_path < "$HANDOFF"

      repo_root="$(git -C "$pane_path" rev-parse --show-toplevel 2>/dev/null || true)"
      # Not just literal "branches": some projects split it by component
      # (branches-web, branches-mobile, branches-backend, ...) - anything
      # whose first path segment under the project root starts with
      # "branches" counts.
      after_home="''${repo_root#"${projects}"/}"
      if [[ ! "$after_home" =~ ^([^/]+)/branches[^/]*(/|$) ]]; then
        clear
        printf 'Not inside a ${projects}/<project>/branches*/<branch> checkout.\n\n'
        printf 'Press Enter to close.\n'
        read -r _ || true
        exit 1
      fi
      project_name="''${BASH_REMATCH[1]}"
      scripts_dir="${projects}/$project_name/scripts"

      if [ ! -d "$scripts_dir" ] || [ -z "$(find "$scripts_dir" -type f -executable -print -quit)" ]; then
        clear
        printf 'No executable scripts found under %s\n\n' "$scripts_dir"
        printf 'Press Enter to close.\n'
        read -r _ || true
        exit 0
      fi

      selected="$(cd "$scripts_dir" && find . -type f -executable -printf '%P\n' | sort | fzf --reverse --prompt="$project_name script> ")"
      [ -n "$selected" ] || exit 0

      clear
      printf 'Running %s (in %s)\n\n' "$selected" "$scripts_dir"
      set +e
      ( cd "$scripts_dir" && "./$selected" )
      rc=$?
      set -e
      printf '\n[exit %d] Press Enter to close.\n' "$rc"
      read -r _ || true
    '';
  };
in
{
  imports = [ ../../projects.nix ];   # home.projectsDirectory

  config = {
    home.packages = [ runScript handoffScript ];
  };
}
