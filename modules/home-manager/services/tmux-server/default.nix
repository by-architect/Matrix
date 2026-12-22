# tmux-server — starts the tmux server in the background.
#
# How it works:
#   1. A user service runs `tmux start-server` once, when the user's services
#      start: at boot, because every user lingers (users.users.<user>.linger
#      in the host file).
#   2. The tmux app's config restores the last saved sessions as the server
#      starts, so they are ready before you attach.
#   3. A rebuild leaves a running server alone (X-SwitchMethod keep-old):
#      restarting this unit would kill every session and every program in it.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/services/tmux-server ];
{ config, pkgs, lib, ... }:
{
  config = {
    # The server starts with no sessions; keep it running until the restore
    # (in the tmux app's config) or you add some.
    programs.tmux.extraConfig = ''
      set -s exit-empty off
    '';

    systemd.user.services.tmux-server = {
      Unit = {
        Description = "Start the tmux server";
        After = [ "graphical-session.target" ];
        X-SwitchMethod = "keep-old";
      };
      Service = {
        Type = "oneshot";
        RemainAfterExit = true;
        # `tmux start-server` bakes whatever environment it's forked with
        # into the server's base environment for its whole lifetime - every
        # future pane inherits from that base unless a later `tmux attach`
        # overrides a var via update-environment (which only affects panes
        # created after that attach, not the base itself). `After =
        # graphical-session.target` only orders this unit after that target
        # is active; it does not wait for Hyprland's own exec-once
        # `systemctl --user import-environment WAYLAND_DISPLAY ...` to have
        # actually run, so this used to race and could start the server
        # before WAYLAND_DISPLAY existed at all, permanently missing it.
        # Wait for systemd's user environment to actually have it first.
        ExecStart = pkgs.writeShellScript "start-tmux-server" ''
          for _ in $(seq 1 50); do
            eval "$(${pkgs.systemd}/bin/systemctl --user show-environment | grep '^WAYLAND_DISPLAY=')" 2>/dev/null
            [ -n "$WAYLAND_DISPLAY" ] && break
            sleep 0.2
          done
          export WAYLAND_DISPLAY
          exec ${pkgs.tmux}/bin/tmux start-server
        '';
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}
