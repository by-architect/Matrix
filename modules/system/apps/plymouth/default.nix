# plymouth — the boot splash screen, shown between the boot menu and the login.
#
# How it works:
#   1. Shows the "rings" animation from adi1090x's theme pack by default.
#   2. silentBoot hides kernel and startup messages, so they do not print over
#      the splash. If the boot fails, an emergency shell still opens.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/plymouth ];
{ config, lib, pkgs, ... }:

let
  cfg = config.programs.plymouth;

  # The theme this module picks when a host says nothing, and the pack that
  # carries it. Overriding `selected_themes` matters: the unfiltered package
  # is every theme adi1090x ships, around 500MB of them.
  defaultTheme = "rings";
  defaultThemePackage = pkgs.adi1090x-plymouth-themes.override {
    selected_themes = [ defaultTheme ];
  };
in
{
  options.programs.plymouth = {
    theme = lib.mkOption {
      type = lib.types.str;
      default = defaultTheme;
      description = ''
        Name of the splash theme to show.

        "bgrt" (the firmware's own logo), "spinner" and "text" come with
        Plymouth. Any other theme needs its package in `themePackages`, and
        this name must match its folder under `share/plymouth/themes/`.
      '';
    };

    themePackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      # Tied to the theme above so the default pair is consistent: keep the
      # default theme and its package comes with it, name another and this
      # empties out rather than building a pack nothing reads.
      default = lib.optional (cfg.theme == defaultTheme) defaultThemePackage;
      defaultText = lib.literalExpression ''
        [ (pkgs.adi1090x-plymouth-themes.override { selected_themes = [ "rings" ]; }) ]
        when `theme` is left at "rings", and [ ] otherwise
      '';
      example = lib.literalExpression ''
        [ (pkgs.adi1090x-plymouth-themes.override { selected_themes = [ "hexagon_2" ]; }) ]
      '';
      description = ''
        Packages that add more splash themes.

        Only the theme named in `theme` is shown; the rest of a pack is just
        installed. So pick single themes from a pack, not the whole pack.
      '';
    };

    silentBoot = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Hide kernel and startup messages so they do not cover the splash.

        Turn this off while fixing a boot problem: then the messages matter
        more than the picture.
      '';
    };
  };

  config = {
    boot.plymouth = {
      enable = true;
      inherit (cfg) theme themePackages;
    };

    # mkDefault throughout: a host that is chasing a boot problem overrides
    # one of these without having to turn the splash off entirely.
    boot.consoleLogLevel = lib.mkIf cfg.silentBoot (lib.mkDefault 0);
    boot.initrd.verbose = lib.mkIf cfg.silentBoot (lib.mkDefault false);

    boot.kernelParams = lib.mkIf cfg.silentBoot [
      # "splash" is not here: the NixOS plymouth module always adds it.
      "quiet"
      # Keep the emergency shell reachable. Everything above hides output, and
      # a boot that fails silently with no way in is the cost of that.
      "boot.shell_on_fail"
      "udev.log_level=3"
      "rd.udev.log_level=3"
      # Stop the text-console cursor from blinking through the splash.
      "vt.global_cursor_default=0"
    ];
  };
}
