# tmux-activity — tracks foreground jobs, Claude replies and project folders.
#
# The shared tmux config detects live agent activity and animates both icons.
# The host can also inspect the pane's terminal and the project checkout.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/services/tmux-activity ];
{ config, pkgs, lib, ... }:
let
  watcherScript = pkgs.writeShellScript "tmux-activity-watcher" ''
    set -uo pipefail

    RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/tmp}/matrix/tmux-activity-watcher"
    mkdir -p "$RUNTIME_DIR"
    exec 200>"$RUNTIME_DIR/lock"
    flock -n 200 || exit 0

    PROJECTS_DIR=${lib.escapeShellArg config.home.projectsDirectory}
    declare -A prev_claude=()       # panes where Claude was answering
    declare -A path_repo_cache=()   # path -> normalized git remote

    # Strips protocol/host and a trailing .git so SSH and HTTPS remotes for
    # the same GitHub repo compare equal.
    normalize_repo() {
      sed -E 's#^(git@|https://|ssh://git@)?github\.com[:/]##; s#\.git$##' <<<"$1"
    }

    # A foreground job normally leaves the terminal in line input mode.
    # Interactive sessions (including the Python clipboard bridge for
    # `pm shell`) use raw input. Keep ordinary Python and Node jobs eligible.
    is_command() {
      local cmd="''${1##*/}" tty="$2" modes
      cmd="''${cmd#-}"
      cmd="''${cmd#.}"
      case "''${cmd%-wrapped}" in
        ""|sh|bash|zsh|dash|ash|fish|ksh|csh|tcsh|nu|pwsh) return 1 ;;
        tmux*|screen|ssh|mosh*|openshell*|matrix-project-*|codex*|claude*) return 1 ;;
        vi|vim|nvim|hx|nano|less|more|man|top|htop|btop|watch|lazygit|yazi|ranger|rmpc) return 1 ;;
      esac
      modes="$(LC_ALL=C stty -F "$tty" -a 2>/dev/null)" || return 1
      [[ "$modes" != *-icanon* ]]
    }

    # Keep empty fields in place (notably the idle agent and window options).
    # A tab is IFS whitespace, which Bash would collapse between fields.
    sep=$'\037'
    format="#{pane_id}$sep#{window_id}$sep#{session_name}$sep#{pane_active}$sep#{pane_dead}$sep#{alternate_on}"
    format+="$sep#{pane_current_command}$sep#{pane_tty}$sep#{E:@matrix-agent}$sep#{@command_running}$sep#{@project_match}$sep#{pane_current_path}"

    while true; do
      if ! panes="$(tmux list-panes -a -F "$format" 2>/dev/null)"; then
        prev_claude=()
        sleep 2
        continue
      fi

      declare -A running=() claude=() window_path=() window_session=()
      declare -A old_running=() old_match=() session_repo_url=()
      while IFS="$sep" read -r pane win session active dead alternate cmd tty agent was_running was_match path; do
        [ -n "$pane" ] || continue
        # Only the active pane determines the project color.
        if [ "$active" = 1 ]; then
          window_path["$win"]="$path"
          window_session["$win"]="$session"
          old_running["$win"]="$was_running"
          old_match["$win"]="$was_match"
        fi

        if [ "$agent" = claude ]; then
          claude["$pane"]=1
        elif [[ -z "$agent" && -n "''${prev_claude[$pane]:-}" ]]; then
          # Codex already rings tmux's bell. Keep its normal white alert.
          tmux set-option -w -t "$win" @needs_attention 1 2>/dev/null || true
        fi
        if [[ -z "$agent" && "$dead" = 0 && "$alternate" = 0 ]] && is_command "$cmd" "$tty"; then
          running["$win"]=1
        fi
      done <<<"$panes"

      prev_claude=()
      for pane in "''${!claude[@]}"; do
        prev_claude["$pane"]=1
      done

      for win in "''${!window_path[@]}"; do
        busy="''${running[$win]:-}"
        if [ "''${old_running[$win]}" != "$busy" ]; then
          tmux set-option -w -t "$win" @command_running "$busy" 2>/dev/null || true
        fi

        session="''${window_session[$win]}"
        if [ -z "''${session_repo_url[$session]+x}" ]; then
          proj_file="$PROJECTS_DIR/$session/project.json"
          url=""
          if [ -f "$proj_file" ]; then
            url=$(jq -r '.repo_url // empty' "$proj_file" 2>/dev/null || true)
          fi
          session_repo_url["$session"]="''${url:+$(normalize_repo "$url")}"
        fi

        match=""
        path="''${window_path[$win]}"
        wanted="''${session_repo_url[$session]}"
        if [ -n "$path" ] && [ -n "$wanted" ]; then
          if [ -z "''${path_repo_cache[$path]+x}" ]; then
            remote=$(git -C "$path" remote get-url origin 2>/dev/null || true)
            path_repo_cache["$path"]="''${remote:+$(normalize_repo "$remote")}"
          fi
          [ "''${path_repo_cache[$path]}" = "$wanted" ] && match=1
        fi
        if [ "''${old_match[$win]}" != "$match" ]; then
          tmux set-option -w -t "$win" @project_match "$match" 2>/dev/null || true
        fi
      done
      sleep 1
    done
  '';
in
{
  imports = [ ../../projects.nix ];   # home.projectsDirectory

  config = {
    systemd.user.services.tmux-activity-watcher = {
      Unit = {
        Description = "Track tmux foreground jobs, Claude replies and project folders";
        After = [ "graphical-session.target" ];
      };
      Service = {
        Type = "simple";
        Restart = "always";
        RestartSec = "10s";
        ExecStart = "${watcherScript}";
        Environment = [
          "PATH=${lib.makeBinPath [ pkgs.tmux pkgs.coreutils pkgs.util-linux pkgs.jq pkgs.git pkgs.gnused ]}"
        ];
        WorkingDirectory = config.home.homeDirectory;
        StandardOutput = "journal";
        StandardError = "journal";
        NoNewPrivileges = true;
      };
      Install = {
        WantedBy = [ "default.target" ];
      };
    };
  };
}
