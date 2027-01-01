# Package the same renderer Home Manager runs on activation.
{ pkgs, printer }:
printer.mkApp {
  name = "matrix-theme";
  displayName = "matrix theme";
  description = "Switch this user's colors and terminal settings without rebuilding.";
  usage = "matrix theme [apply | list | current | add | edit | remove] [NAME] [--pick] [--json]";
  help = [
    {
      section = "Commands";
      items = [
        { action = "apply [NAME | --pick]"; desc = "Switch all registered apps. Without a name, choose with fzf."; }
        { action = "list [--pick]"; desc = "Mark the active theme with *. With --pick, print one name without switching."; }
        { action = "current"; desc = "Show the active name (default). Use --json for the applied colors and settings."; }
        { action = "add NAME [--from THEME | --pick]"; desc = "Copy the active theme, a named theme or one you pick."; }
        { action = "edit [NAME | --pick]"; desc = "Edit a copy in VISUAL, EDITOR or Vim. Saving the active theme reapplies it."; }
        { action = "remove NAME | --pick"; desc = "Remove an inactive personal theme or reset its built-in override."; }
      ];
    }
    {
      section = "Options";
      items = [
        { action = "--pick"; desc = "Pick with fzf. Used alone, choose and apply a theme. Esc cancels."; }
        { action = "--json"; desc = "Print machine-readable output for scripts and QuickShell."; }
      ];
    }
  ];
  paths = [
    { name = "profiles"; path = "$XDG_CONFIG_HOME/matrix/theme/profiles/"; desc = "Your JSON profiles and built-in overrides"; }
    { name = "current"; path = "$XDG_CONFIG_HOME/matrix/theme/current/theme.json"; desc = "Applied settings, with ~/.config as the default config directory"; }
  ];
  runtimeInputs = [ pkgs.fzf pkgs.procps pkgs.tmux pkgs.vim ];
  text = ''
    if help_wanted "$@"; then
      help_output "$@"
      exit
    fi
    exec ${pkgs.python3}/bin/python3 -I ${../../../modules/home-manager/theme}/theme.py "$@"
  '';
}
