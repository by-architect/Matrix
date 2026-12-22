# qutebrowser workspaces — Zen's spaces, folders, pinned tabs, essentials and
# containers, with a sidebar, in qutebrowser.
#
# How it works:
#   1. Puts the plugin (plugin/, a Python package) at
#      ~/.config/qutebrowser/workspaces and starts it from config.py
#      (programs.qutebrowser.extraConfig).
#   2. A sidebar takes the place of qutebrowser's tab bar: the Essentials,
#      the space's folders and pinned tabs, its normal tabs, the spaces.
#      Clicks, drag and drop and right-click menus do the rest; the :ws-*
#      commands do it from the keyboard (keys: keyBindings in ../default.nix,
#      "Workspaces"; the list: plugin/commands.py). Alt+j/k go through the
#      tabs the sidebar shows that are awake (not the Essentials, not the
#      sleeping ones), Ctrl+Tab through the tabs used last (Ctrl held),
#      Alt+<n> to Essential n, and Ctrl+Alt+j/k move a marked row in the
#      sidebar that Ctrl+Alt+Enter opens (a tab) or opens and closes (a
#      folder). Closing a tab shows the next awake one (never a sleeping
#      one); with none awake, the space shows its empty page, as Zen does:
#      no start page opens.
#   3. It is drawn like Zen's (plugin/sidebar.py, with Zen's sizes and
#      colors): back/forward/reload and the page's address at its top (the
#      status bar drops its address while the sidebar shows), the page set
#      in with rounded corners. Each space has Zen's colors (plugin/theme.py
#      computes them as Zen does; :ws-color, or right click on its name):
#      the sidebar, the frame and the status bar take them. A sideways swipe
#      over it, the tilt wheel, Ctrl+wheel and the mouse's side buttons show
#      the space beside. Zen's space icons, its folder icon
#      (zen_folder.py) and its color math (theme.py) keep Zen's MPL 2.0:
#      plugin/NOTICE.md.
#   4. Everything is saved to ~/.local/share/qutebrowser/workspaces.json, in
#      the layout of Zen's own session file (a space's colors as Zen's
#      theme, so Zen's sync can carry them later), with backups in
#      workspaces-backup/ beside it. :ws-import-zen brings Zen's spaces,
#      folders, pinned tabs and containers over (again: replaced, not doubled).
#   5. A container is a QtWebEngine profile of its own (own cookies, logins,
#      site data), kept in ~/.local/share/qutebrowser/webengine-containers/.
#   6. The container picker (containers-script.nix, the userscript
#      matrix-containers) lists them in the basic picker the runner uses:
#      Alt+E opens the current tab again in the one picked, and the runner
#      (Alt+,) has that and the space's own container. "temp" there (or
#      :ws-open temp) is a temporary container (white): in memory only,
#      shared by the tabs opened from it, gone with its cookies when its last
#      tab closes. No tab runs without a container: a space with none gives
#      each new tab a new temporary one, and a tab opened from a page goes to
#      the space's container, not the page's.
#   7. A home-manager switch reloads config.py (options below); a change to
#      the plugin's code takes effect when qutebrowser is started again.
#   8. VPN, Tor and custom DNS (../routes, plugin/route.py): a tab sent
#      through a VPN, Tor or custom DNS runs in a temporary container that
#      goes that way (the proxy's login is the profile's), the tabs it opens
#      too; the sidebar marks it.
#   9. Sync with Zen (plugin/sync.py, plugin/zen_sync.py, and the helper
#      matrix-zen-sync below: zensync/zensync.py): the spaces are records of
#      Zen's own "Spaces" sync engine in Mozilla's Firefox Sync, so Zen on any
#      device signed in to the same Mozilla account shares them.
#      :ws-sync-login shows Mozilla's sign-in page in a private window (the
#      helper keeps the sign-in in ~/.local/share/qutebrowser/zen-sync,
#      readable by the user only), then asks to send these spaces and tabs
#      to the account (they replace what it has; nothing here changes);
#      :ws-sync-join merge|zen joins the other ways. Then it syncs at start,
#      every 5 minutes and after changes.
#
# Tests: tests/qutebrowser-workspaces-test.sh (the data model, Zen's files,
# and a real hidden qutebrowser driven through every command, the container
# picker too).
#
# Use it:      imported by ../default.nix.
{ config, lib, pkgs, ... }:

let
  picker = "${config.programs.picker.package}/bin/matrix-picker";

  # VPN, Tor and custom DNS per tab (../routes): the proxy's port, the VPN
  # folder and the hosts file.
  routes = lib.attrByPath [ "programs" "qutebrowser" "routes" ] { } config;
  routesOption = lib.optionalString (routes.enable or false)
    '', routes={"port": ${toString routes.port}, "ovpn_folder": ${builtins.toJSON routes.ovpnFolder}, "hosts_file": ${builtins.toJSON routes.hostsFile}}'';

  containers = pkgs.writeShellApplication {
    name = "matrix-containers";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      PICKER=${lib.escapeShellArg picker}
    '' + import ./containers-script.nix { };
  };

  # The network half of the sync with Zen (zensync/zensync.py): Mozilla's
  # sign-in, the token server, Firefox Sync's storage and its encryption.
  zenSync = pkgs.writeShellApplication {
    name = "matrix-zen-sync";
    runtimeInputs = [ (pkgs.python3.withPackages (ps: [ ps.cryptography ])) ];
    text = ''exec python3 ${./zensync/zensync.py} "$@"'';
  };
in
{
  xdg.configFile."qutebrowser/workspaces".source = ./plugin;

  # Where `spawn --userscript matrix-containers` finds it (one file, as the
  # other userscripts in ../default.nix).
  xdg.configFile."qutebrowser/userscripts/matrix-containers".source =
    "${containers}/bin/matrix-containers";

  # The runner (Alt+,) lists the container commands too.
  programs.qutebrowser.runnerCommands = [
    { name = "New tab in a temporary container"; command = "cmd-set-text -s :ws-open temp"; }
    { name = "Open this tab again in a container"; command = "spawn --userscript matrix-containers tab"; }
    { name = "New tabs of this space open in a container"; command = "spawn --userscript matrix-containers space"; }
    { name = "New container"; command = "cmd-set-text -s :ws-container-new"; }
  ];

  # Options (plugin/__init__.py): position "left"/"right", width, show,
  # hide_tab_bar, pins_navigate, routes (VPN, Tor, DNS: ../routes), sync
  # (with Zen: its helper; normal_tabs as Zen's "normal tabs" setting).
  programs.qutebrowser.extraConfig = ''
    # Zen-like workspaces: modules/home-manager/apps/qutebrowser/workspaces
    import workspaces
    workspaces.setup(c, config, position="left", width=250${routesOption},
                     sync={"helper": "${zenSync}/bin/matrix-zen-sync", "normal_tabs": True})
  '';
}
