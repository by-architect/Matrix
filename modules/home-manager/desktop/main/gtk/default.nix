# gtk — the GTK theme, icons and cursor (Adwaita, dark) for the desktop.
{ pkgs, config, lib, ... }:

# The theme's name, once: it is used three times below.
let
  gtkTheme = "Adwaita-dark";
  colors = ''@import url("file://${config.xdg.configHome}/matrix/theme/current/gtk.css");'';
in
{
  imports = [ ../../../theme ];

  config = {
    programs.matrix-theme.templates."gtk.css" = ./theme.css;
    gtk = {
      gtk3.extraCss = lib.mkBefore colors;
      gtk4.extraCss = lib.mkBefore colors;
      enable = true;

      theme = {
        name = gtkTheme;
        package = pkgs.gnome-themes-extra;
      };

      iconTheme = {
        name = "Adwaita";
        package = pkgs.adwaita-icon-theme;
      };

      cursorTheme = {
        name = "Adwaita";
        package = pkgs.adwaita-icon-theme;
        size = 24;
      };

      gtk3.extraConfig = {
        gtk-application-prefer-dark-theme = true;
      };

      gtk4.extraConfig = {
        gtk-application-prefer-dark-theme = true;
      };

      gtk4.theme = null;
    };

    # DConf settings for GTK applications
    dconf.settings = {
      "org/gnome/desktop/interface" = {
        gtk-theme = gtkTheme;
        color-scheme = "prefer-dark";
      };
    };

    # Set environment variables for GTK applications
    home.sessionVariables = {
      # GTK_THEME wants "Family:variant", not the package name.
      GTK_THEME = builtins.replaceStrings [ "-" ] [ ":" ] gtkTheme;
    };
  };
}
