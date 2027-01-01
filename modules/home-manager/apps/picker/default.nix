# picker — the basic picker: pick one line from a list, in a small menu.
#
# How it works:
#   1. Installs `matrix-picker`. It takes the choices on stdin, one per line,
#      shows them in a menu and prints the one you pick. Esc prints nothing
#      and exits 1. --index prints the picked line's number (from 0) instead.
#        printf '%s\n' red green blue | matrix-picker --prompt "Color › " --placeholder "Pick a color"
#      --input asks for a line of text instead (no choices), and --password
#      asks for one that is hidden while typed.
#   2. The menu is fuzzel, in the shared theme's colors, with the placeholder
#      text in the empty search box. It runs fuzzel from the Nix store, so it
#      works on any host, with or without the desktop module.
#   3. A host with another menu (rofi, wofi, bemenu, dmenu) sets `command`,
#      `inputCommand` and `passwordArgs`. {prompt} and {placeholder} in them
#      are filled in on every call, so the scripts that use the picker stay
#      the same.
#   4. Other modules run it by its store path, config.programs.picker.package,
#      and import this module so it is there: the qutebrowser runner and its
#      Bitwarden fill do.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/picker ];
{ config, lib, pkgs, ... }:

let
  cfg = config.programs.picker;
  # fuzzel takes RRGGBBAA without the leading "#".
  ui = builtins.mapAttrs (name: _: "@ui.${name}:hex@ff") (import ../../theme/palette.nix).ui;
  themePath = "${config.xdg.configHome}/matrix/theme/current/picker.ini";

  # Read only by the picker's own fuzzel (--config), so fuzzel started any
  # other way keeps its own settings.
  fuzzelConfig = pkgs.writeText "matrix-picker-fuzzel.ini" (lib.generators.toINI { } {
    main = {
      lines = 12;
      width = 60;
      horizontal-pad = 16;
      vertical-pad = 10;
      inner-pad = 6;
    };
    colors = {
      background = ui.bg;
      text = ui.fg;
      prompt = ui.accent;
      placeholder = ui.fgDim;
      input = ui.fg;
      match = ui.accent;
      selection = ui.selectionBg;
      selection-text = ui.selectionFg;
      selection-match = ui.accentAlt;
      counter = ui.fgDim;
      border = ui.border;
    };
    # Alt+j / Alt+k go down / up, as Alt+j / Alt+k go to the next / previous
    # tab in qutebrowser. Setting a key replaces fuzzel's own, so those stay.
    key-bindings = {
      next = "Down Control+n Mod1+j";
      prev = "Up Control+p Mod1+k";
    };
    border = {
      width = 1;
      radius = 8;
    };
  });

  picker = pkgs.writeShellApplication {
    name = "matrix-picker";
    text = ''
      MENU=(${lib.escapeShellArgs cfg.command})
      INPUT=(${lib.escapeShellArgs cfg.inputCommand})
      PASSWORD_ARGS=(${lib.escapeShellArgs cfg.passwordArgs})
    '' + import ./picker-script.nix { };
  };
in
{
  imports = [ ../../theme ];

  options.programs.picker = {
    command = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      default = [
        "${pkgs.fuzzel}/bin/fuzzel"
        "--config=${themePath}"
        "--dmenu"
        "--only-match"
        "--minimal-lines"
        "--prompt={prompt}"
        "--placeholder={placeholder}"
      ];
      defaultText = lib.literalExpression
        ''[ "''${pkgs.fuzzel}/bin/fuzzel" "--dmenu" "--prompt={prompt}" "--placeholder={placeholder}" … ]'';
      description = ''
        The menu the picker shows, as a program and its arguments. It gets
        the choices on stdin, one per line, and prints the one picked; exiting
        non-zero means nothing was picked. In every argument, {prompt} and
        {placeholder} are replaced with the texts the caller gives.

        For other menus:
        [ "rofi" "-dmenu" "-i" "-p" "{prompt}" ],
        [ "wofi" "--dmenu" "--prompt" "{placeholder}" ],
        [ "bemenu" "-i" "-p" "{prompt}" ],
        [ "dmenu" "-i" "-p" "{prompt}" ] (X11).
      '';
    };

    inputCommand = lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      default = [
        "${pkgs.fuzzel}/bin/fuzzel"
        "--config=${themePath}"
        "--dmenu"
        "--prompt-only={prompt}"
        "--placeholder={placeholder}"
      ];
      defaultText = lib.literalExpression
        ''[ "''${pkgs.fuzzel}/bin/fuzzel" "--dmenu" "--prompt-only={prompt}" "--placeholder={placeholder}" … ]'';
      description = ''
        The menu that asks for a line of text (matrix-picker --input), as a
        program and its arguments, with {prompt} and {placeholder} as in
        command. It gets no choices and prints what was typed. For rofi:
        [ "rofi" "-dmenu" "-p" "{prompt}" ].
      '';
    };

    passwordArgs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "--password" ];
      description = ''
        What inputCommand gets added to hide the text while it is typed
        (matrix-picker --password, for a password or a secret). For rofi:
        [ "-password" ].
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = picker;
      readOnly = true;
      internal = true;
      description = "The matrix-picker command, for other modules to run by its store path.";
    };
  };

  config.programs.matrix-theme.templates."picker.ini" = fuzzelConfig;
  config.home.packages = [ picker ];
}
