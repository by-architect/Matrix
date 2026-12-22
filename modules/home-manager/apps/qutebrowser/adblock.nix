# adblock — qutebrowser's own ad blocker, with good lists, kept up to date, and
# switched on and off from the runner (Alt+Enter). default.nix imports it.
#
# How qutebrowser blocks ads: before a page's request goes out, Brave's adblock
# engine (the `adblock` Python package, which nixpkgs' qutebrowser brings)
# checks it against ABP-style filter lists such as EasyList. A request that
# matches is never sent, so the ad, tracker or malware script never loads.
# qutebrowser stops there: it does not hide parts of pages, and YouTube's video
# ads come from the same servers as the videos.
#
# How it works here:
#   1. Settings: blocking on, with Brave's engine only (method "adblock") and
#      the lists in `adblock.lists`. The hosts lists are emptied: that older
#      blocker is not used, but :adblock-update would download them anyway.
#   2. Lists: uBlock Origin's default ones (EasyList, EasyPrivacy and its
#      own) and HaGeZi's Multi PRO mini, which blocks the trackers, telemetry
#      and ad servers the others miss (125 of the 126 hosts of
#      adblock.turtlecute.org's test from any site; uBlock Origin keeps the
#      last one, ads.tiktok.com, unblocked on purpose). AdGuard's lists add
#      nothing to these there, and AdGuard Base has rules for that test page
#      alone, which make the test say 100% whatever else blocks. The plugin
#      (4.) fixes the lists for qutebrowser's engine as they are read.
#      :adblock-update downloads them and keeps the engine in
#      adblock-cache.dat, in qutebrowser's data folder; qutebrowser never
#      updates them by itself. A timer (qutebrowser-adblock-update, every 10
#      minutes) asks the running qutebrowser to, when they are missing, older
#      than `adblock.updateDays` days or not the configured ones
#      (adblock-update-script.nix). It asks at most once an hour, and does
#      nothing while qutebrowser is closed; a qutebrowser started with other
#      lists than it read last downloads them by itself.
#   3. Switches (adblock-script.nix, in the runner): Adblock on or off
#      everywhere, on or off for this site (the page's host and every host
#      below it), its status, and updating the lists. The choices are kept in
#      matrix-adblock.json in the data folder, and the Python at the end of
#      config.py (below) sets them again at every start.
#   4. The plugin (adblock-plugin/, loaded by config.py like the workspaces)
#      does the rest with the same engine and lists: it hides the parts of
#      pages the lists name as ads (element hiding, `adblock.hideElements`),
#      also the ones a page adds after it loaded, and on YouTube takes the
#      ads out of the videos (`adblock.youtube`). It follows the switches
#      above. It also fixes each list as qutebrowser reads it: the engine
#      (from 2022) knows no "!#if" lines and misreads one kind of uBlock
#      Origin rule, which would turn element hiding off on every site.
{ config, lib, pkgs, ... }:

let
  cfg = config.programs.qutebrowser.adblock;
  pyBool = b: if b then "True" else "False";

  adblockScript = pkgs.writeShellApplication {
    name = "matrix-adblock";
    runtimeInputs = [ pkgs.jq pkgs.coreutils ];
    text = import ./adblock-script.nix { };
  };

  # Changes when the lists do. The plugin writes down the one of the lists
  # qutebrowser read, and the timer (or qutebrowser at start) has them
  # downloaded again when it is not this one.
  listsHash = builtins.hashString "sha256" (lib.concatStringsSep "\n" cfg.lists);

  updater = pkgs.writers.writePython3Bin "matrix-adblock-update"
    { flakeIgnore = [ "E501" ]; }
    (import ./adblock-update-script.nix {
      dataDir = "${config.xdg.dataHome}/qutebrowser";
      inherit (cfg) updateDays;
      inherit listsHash;
    });
in
{
  options.programs.qutebrowser.adblock = {
    lists = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # uBlock Origin's .min.txt lists have the lists they !#include in them.
      default = [
        "https://easylist.to/easylist/easylist.txt"
        "https://easylist.to/easylist/easyprivacy.txt"
        "https://ublockorigin.github.io/uAssets/filters/filters.min.txt"
        "https://ublockorigin.github.io/uAssets/filters/privacy.min.txt"
        "https://ublockorigin.github.io/uAssets/filters/badware.min.txt"
        "https://ublockorigin.github.io/uAssets/filters/quick-fixes.min.txt"
        "https://ublockorigin.github.io/uAssets/filters/unbreak.min.txt"
        "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=adblockplus&showintro=0&mimetype=plaintext"
        "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/adblock/pro.mini.txt"
      ];
      defaultText = lib.literalMD "uBlock Origin's default lists (EasyList, EasyPrivacy, Peter Lowe's, and its own Ads, Privacy, Badware risks, Quick fixes and Unbreak), and HaGeZi's Multi PRO mini";
      example = lib.literalExpression ''
        options.programs.qutebrowser.adblock.lists.default
          ++ [ "https://filters.adtidy.org/extension/ublock/filters/13.txt" ]  # AdGuard Turkish
      '';
      description = ''
        Filter lists to block with, as web addresses of ABP-style .txt lists.
        Lists that pull in others with !#include lines, like uBlock Origin's
        filters.txt, only bring their own lines: qutebrowser does not follow
        them (uBlock Origin's .min.txt versions have them in). After a
        change, qutebrowser downloads the lists at its next start.
      '';
    };

    updateDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2;
      description = "Days the lists may age before qutebrowser is asked to download them again.";
    };

    hideElements = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Hide the parts of pages the lists name as ads (element hiding). Without
        it the ads' requests are still blocked, but their empty boxes stay.
      '';
    };

    youtube = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Take the ads out of YouTube's videos and hide its ad shelves and banners.
        The script that does it: adblock-plugin/youtube.js.
      '';
    };
  };

  config = {
    programs.qutebrowser.settings.content.blocking = {
      enabled = true;
      method = "adblock";
      adblock.lists = cfg.lists;
      hosts.lists = [ ];
    };

    # The runner's choices (adblock-script.nix), set again at every start. A
    # site is its host and every host below it, or just the address for an IP
    # address or a name without a dot, the same as the script makes it. Broadest
    # first: qutebrowser takes the newest matching pattern, so the narrowest
    # site wins.
    programs.qutebrowser.extraConfig = ''
      def _matrix_adblock_choices():
          import json
          import re
          try:
              saved = json.loads((config.datadir / "matrix-adblock.json").read_text())
          except (OSError, ValueError):
              return
          if not isinstance(saved, dict):
              return
          if saved.get("enabled") is False:
              config.set("content.blocking.enabled", False)
          sites = saved.get("sites")
          sites = sites if isinstance(sites, dict) else {}
          for host, on in sorted(sites.items(), key=lambda item: len(item[0])):
              exact = "." not in host or re.fullmatch(r"[0-9.]+", host)
              pattern = "*://" + ("" if exact else "*.") + host + "/*"
              try:
                  config.set("content.blocking.enabled", bool(on), pattern)
              except Exception:
                  pass


      _matrix_adblock_choices()

      # Element hiding and YouTube: modules/home-manager/apps/qutebrowser/adblock-plugin
      import matrix_adblock
      matrix_adblock.setup(c, config, hide_elements=${pyBool cfg.hideElements}, youtube=${pyBool cfg.youtube}, lists="${listsHash}")
    '';

    # The plugin, where config.py imports it from (as the workspaces).
    xdg.configFile."qutebrowser/matrix_adblock".source = ./adblock-plugin;

    # Next to the other userscripts (default.nix), one file each.
    xdg.configFile."qutebrowser/userscripts/matrix-adblock".source = "${adblockScript}/bin/matrix-adblock";

    systemd.user.services.qutebrowser-adblock-update = {
      Unit.Description = "Have qutebrowser download its adblock lists when they are old";
      Service = {
        Type = "oneshot";
        ExecStart = "${updater}/bin/matrix-adblock-update";
      };
    };
    systemd.user.timers.qutebrowser-adblock-update = {
      Unit.Description = "Check qutebrowser's adblock lists every 10 min";
      Timer = {
        OnBootSec = "2min";
        OnUnitActiveSec = "10min";
      };
      Install.WantedBy = [ "timers.target" ];
    };
  };
}
