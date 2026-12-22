# lmms — the LMMS music studio, sharp on the Wayland desktop.
#
# How it works:
#   1. nixpkgs builds LMMS without Qt's Wayland plugin, so it runs through
#      XWayland and looks blurry on the scaled laptop screen.
#   2. This wraps LMMS and adds the plugin, so it runs as a real Wayland app.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/lmms ];
{ lib, config, pkgs, ... }:

let

  # A wrapper, not overrideAttrs, which would rebuild all of LMMS from source.
  # The plugin must come from the same Qt version as qtbase, and from
  # qtwayland's `bin` output: the default output has no plugins in it.
  lmms-wayland = pkgs.symlinkJoin {
    name = "lmms-wayland-${pkgs.lmms.version}";
    paths = [ pkgs.lmms ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      wrapProgram $out/bin/lmms \
        --prefix QT_PLUGIN_PATH : "${pkgs.libsForQt5.qtwayland.bin}/${pkgs.libsForQt5.qtbase.qtPluginPrefix}" \
        --unset QT_QPA_PLATFORMTHEME
    '';
  };
in
{
  config = {
    home.packages = [ lmms-wayland ];
  };
}
