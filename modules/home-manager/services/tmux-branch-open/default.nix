# tmux-branch-open — Alt+u opens a project branch in a new tmux window.
#
# How it works:
#   1. Alt+u (a tmux key bind) saves the session and the pane's folder to a
#      small file, then opens a popup running `tmux-branch-open`.
#   2. It finds the project from that folder and lists every checkout under
#      ~/Projects/<project>/branches*/.
#   3. Pick one with fzf. Claude runs in the checkout's OpenShell sandbox
#      when enabled. The right pane remains a host shell for builds.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/services/tmux-branch-open ];
{ config, pkgs, lib, osConfig ? { }, ... }:
let
  # Where the projects live on this machine (home.projectsDirectory).
  projects = config.home.projectsDirectory;
  agent = if (osConfig.services.t3code.projectHosts or [ ]) != [ ]
    then ''pm shell --branch resume || exec "$SHELL"''
    else "claude --continue";

  # Saves the session and pane folder for the popup: asked from inside the
  # popup, tmux can answer for the wrong pane when many clients are attached.
  # Its own file, so it never races tmux-script-run.
  handoffScript = pkgs.writeShellApplication {
    name = "tmux-branch-open-prepare";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      dir="''${XDG_RUNTIME_DIR:-/tmp}/matrix/tmux-branch-open"
      mkdir -p "$dir"
      printf '%s\n%s\n' "$1" "$2" > "$dir/current"
    '';
  };

  # The popup Alt+u opens. A project may have several branches* folders
  # (branches-web, branches-mobile, …); all of them are listed.
  branchOpenScript = pkgs.writeShellApplication {
    name = "tmux-branch-open";
    runtimeInputs = [ pkgs.tmux pkgs.git pkgs.fzf pkgs.findutils pkgs.gnused pkgs.coreutils ];
    text = ''
      HANDOFF="''${XDG_RUNTIME_DIR:-/tmp}/matrix/tmux-branch-open/current"
      if [ ! -f "$HANDOFF" ]; then
        echo "tmux-branch-open: no $HANDOFF - launch this via tmux's Alt+u bind, not directly" >&2
        exit 1
      fi
      {
        IFS= read -r session
        IFS= read -r pane_path
      } < "$HANDOFF"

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
      project_dir="${projects}/$project_name"

      # Every branches*-prefixed directory directly under the project root -
      # usually just "branches", but a monorepo-style project can have
      # several (branches-web, branches-mobile, ...) side by side.
      mapfile -t branches_dirs < <(find "$project_dir" -mindepth 1 -maxdepth 1 -type d -name 'branches*' | sort)

      if [ "''${#branches_dirs[@]}" -eq 0 ]; then
        clear
        printf 'No branches* directory found under %s\n\n' "$project_dir"
        printf 'Press Enter to close.\n'
        read -r _ || true
        exit 0
      fi

      # One entry per branch, tab-separated "label\ttarget path". Only
      # prefixed with its branches* directory's own name when there's more
      # than one of them - otherwise indistinguishable branch names across
      # components (e.g. two "main"s) would collide in the picker; with
      # just one branches* dir (the common case) the label stays bare,
      # matching how this looked before multi-component projects existed.
      multi=0
      [ "''${#branches_dirs[@]}" -gt 1 ] && multi=1
      entries=""
      for bd in "''${branches_dirs[@]}"; do
        bd_name="$(basename "$bd")"
        while IFS= read -r b; do
          [ -n "$b" ] || continue
          if [ "$multi" -eq 1 ]; then
            entries="$entries$bd_name/$b"$'\t'"$bd/$b"$'\n'
          else
            entries="$entries$b"$'\t'"$bd/$b"$'\n'
          fi
        done < <(find "$bd" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%f\n')
      done

      if [ -z "$entries" ]; then
        clear
        printf 'No branches found under %s\n\n' "$project_dir"
        printf 'Press Enter to close.\n'
        read -r _ || true
        exit 0
      fi

      chosen="$(printf '%s' "$entries" | sort | fzf --reverse --with-nth=1 --delimiter=$'\t' --prompt="$project_name branch> ")"
      [ -n "$chosen" ] || exit 0

      label="''${chosen%%$'\t'*}"
      target_dir="''${chosen#*$'\t'}"
      win_name="''${label//\//-}"

      # -P -F prints the identity of what was just created, so the split
      # below targets the exact new window regardless of any name
      # collision with an existing one.
      # The new pane expands SHELL.
      # shellcheck disable=SC2016
      new_win_id="$(tmux new-window -t "$session" -n "$win_name" -c "$target_dir" -P -F '#{window_id}' ${lib.escapeShellArg agent})"
      tmux split-window -dh -t "$new_win_id" -c "$target_dir"
    '';
  };
in
{
  imports = [ ../../projects.nix ];   # home.projectsDirectory

  config = {
    home.packages = [ branchOpenScript handoffScript ];
  };
}
