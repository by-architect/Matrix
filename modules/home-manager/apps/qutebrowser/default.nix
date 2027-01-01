# qutebrowser — a keyboard-driven web browser, with this repo's config.
#
# How it works:
#   1. Installs qutebrowser and the Python packages its user scripts need.
#   2. home-manager writes config.py; a home-manager switch reloads it in a
#      running qutebrowser.
#   3. Key binds are keyBindings below (every command on Alt).
#   4. Dark Reader runs as a user script on every page (darkreader.nix), in
#      the shared theme's colors, with its helper as a second user script in
#      the page's own world (so pages refusing inline scripts still get it);
#      Alt+d turns it off or on for a site.
#   5. Duck Addresses (duck-script.nix): Alt+Shift+e makes a new private @duck.com
#      address, copies it and, while typing, puts it in the field. The token
#      comes from the vault item duckduckgo.com (duckAccount, set in the host
#      file); `qute-duck login` gets one.
#   6. Alt+Enter opens the runner (runner-script.nix): the commands of the
#      user scripts (runner-data.nix: fill with Bitwarden, passkeys, a new Duck
#      Address, adblock and Dark Reader on or off, …) in the basic picker
#      (modules/home-manager/apps/picker, imported here); the one picked runs
#      in qutebrowser. A host adds its own with runnerCommands.
#   7. The Bitwarden commands (bitwarden-script.nix) read the vault the builds
#      read, with the login the first build made: nx-vault's copy in
#      /run/matrix-vault, which they fetch first (nx-vault pull) when it is
#      missing or older than ten minutes. No master password, no other login.
#      They fill logins and one-time codes, save a typed login, make a login
#      for a site (with a Duck Address), new passwords and usernames, save an
#      authenticator secret from a QR code, keep passkeys, and fill payment
#      card forms with the vault's cards (card-fill.nix; a form in another
#      site's payment frame through card-frame.nix); what they save goes
#      into the vault (nx-vault login). page-fill.nix is the part that runs
#      in the page.
#   8. Passkeys: passkey.user.js (passkey-shim.nix) stands in for the
#      browser's passkey dialog on every page; Alt+Enter, Passkey answers the
#      page with a passkey from the vault, or saves a new one there, user-
#      verified with the master password from the vault's own login item
#      (nx-vault check-password --from-vault): nothing is asked.
#   9. The vault's menus open by themselves (autofill = true): a focused login
#      or sign-up field opens the login menu (a new login with a Duck Address
#      on top for a sign-up), a one-time code field the code menu, a payment
#      card field the card menu (when the vault has a card), a page that
#      asks for a passkey the passkey menu, and a login sent that the vault
#      does not have the menu to save it or update one of the site's. The page
#      script autofill-watch.nix tells config.py's hook (autofill-hook.nix).
#  10. Ads, trackers and malware are blocked by qutebrowser's own blocker
#      (adblock.nix): good lists, kept up to date by a timer, and switched on
#      or off, everywhere or for a site, from the runner. Its plugin
#      (adblock-plugin/) also hides the ads' empty boxes on pages and takes
#      the ads out of YouTube's videos.
#  11. Downloads go to fct (fct = true, with fct's browser part on): aria2c
#      does them, with live progress in `fct status` and the bar, a record
#      and a notification, as Zen's fct add-on does (downloads-hook.nix in
#      config.py, matrix-download, then fct-browser-host and fct-download).
#      Where to save one is asked in the path picker. The runner turns it off
#      and on again. A tab that goes through a VPN, Tor or custom DNS keeps
#      its downloads in qutebrowser (aria2c would go around them).
#  12. Choosing a file for a page ("upload") opens the path picker too
#      (pathPicker = true, with matrix/home/path-picker imported), and so does
#      the question where to save a download qutebrowser does itself
#      (download-picker-hook.nix in config.py).
#  13. Search shortcuts (searchEngines below: yy YouTube, gh, nx, …) and
#      Ctrl+L as in a browser (address-hook.nix): the address, or a search
#      page's words after its shortcut, selected; typing replaces them, and
#      Enter opens it in this tab.
#  14. It is the default browser unless Zen is installed too. Set
#      defaultBrowser to true to prefer it even then. p and P open
#      the clipboard in this tab and in a new one.
#  15. A network that wants a sign-in first (a captive portal) gets a warning
#      with an "Open login page" button, as Firefox and Zen give: a thread in
#      qutebrowser while it runs (network-login.nix, `networkLogin`).
#  16. VPN and Tor (routes/, `routes`): the runner sends one tab, or all of
#      qutebrowser, through a VPN (an .ovpn file of ~/.local/share/qutebrowser/ovpn,
#      picked in the picker) or through Tor, and back direct. Everything
#      goes through a proxy on this machine that sends each tab its way; a
#      VPN runs in a network namespace of its own, so only its tabs use it.
#      The sidebar marks those tabs with a shield (VPN) or an onion (Tor).
#      Custom DNS the same way: entries like /etc/hosts' ("203.0.113.7
#      example.com"), added and removed from the runner, used by the tabs
#      sent that way (a blue globe in the sidebar).
#  17. The rest of the config (settings, custom.css, other user scripts) is
#      being rewritten from scratch; until then qutebrowser uses its defaults.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/qutebrowser ];
{ lib, config, options, pkgs, ... }:

let
  cfg = config.programs.qutebrowser;
  # Every command sits on Alt (the same chords as tmux and rmpc where they mean the same thing);
  # the Alt binds work in insert mode too, so also while typing in a text field. qutebrowser's
  # own defaults (o, d, H, …) stay as they are.
  keyBindings = {
    normal = {
      # Tabs
      "<Alt-j>" = "ws-tab-next";  # Next awake tab (not the sleeping ones or the Essentials)
      "<Alt-k>" = "ws-tab-prev";  # Previous awake tab (not the sleeping ones or the Essentials)
      "<Ctrl-Tab>" = "ws-tab-recent";  # The tab used before this one; with Ctrl held, Tab again goes further back
      "<Ctrl-Shift-Tab>" = "ws-tab-recent --back";  # The same the other way (forward again through the tabs used last)

      # Workspaces
      "<Ctrl-Alt-j>" = "ws-cursor-next";  # Mark the next row in the sidebar (folders and sleeping tabs too)
      "<Ctrl-Alt-k>" = "ws-cursor-prev";  # Mark the previous row in the sidebar
      "<Ctrl-Alt-Return>" = "ws-cursor-open";  # Open the marked row: its tab, or open/close its folder

      # Tabs
      "<Alt-Shift-j>" = "ws-tab-move +";  # Move this tab a row down the sidebar (out of the pinned tabs at their end)
      "<Alt-Shift-k>" = "ws-tab-move -";  # Move this tab a row up the sidebar (into the pinned tabs at the top)
      "<Alt-t>" = "cmd-set-text -s :open -t";  # New tab (asks for the address)
      "<Alt-w>" = "tab-close";  # Close the current tab
      "<Alt-Shift-t>" = "undo";  # Reopen the last closed tab
      "<Alt-u>" = "ws-tab-reset";  # Take this pinned tab back to the page it was pinned on
      "<Alt-f>" = "cmd-set-text -s :tab-select";  # Fuzzy-find and jump to a tab
      "<Alt-p>" = "tab-pin";  # Pin or unpin the current tab
      "<Alt-m>" = "tab-mute";  # Mute or unmute the current tab

      # Page
      "<Alt-h>" = "back";  # Go back
      "<Alt-l>" = "forward";  # Go forward
      "<Alt-o>" = "cmd-set-text -s :open";  # Open an address in this tab
      "<Alt-Shift-o>" = "cmd-set-text :open {url:pretty}";  # Edit the current address
      "<Ctrl-l>" = "matrix-address-edit";  # Edit the address or the search, or type something new (opens in this tab)
      # The clipboard (normal mode only, so typing p in a page's field still types it); they take
      # the place of qutebrowser's pp / Pp (unbound below).
      "p" = "open -- {clipboard}";  # Open the clipboard (an address or words to search) in this tab
      "P" = "open -t -- {clipboard}";  # Open the clipboard (an address or words to search) in a new tab
      "<Alt-r>" = "reload";  # Reload the page
      "<Alt-Shift-r>" = "reload -f";  # Reload the page, skipping the cache
      "<Alt-s>" = "cmd-set-text /";  # Search the page
      "<Alt-y>" = "yank";  # Copy the page's address
      "<Alt-d>" = "jseval --quiet --world user darkReaderToggle()";  # Turn Dark Reader off or on for this site

      # Duck
      "<Alt-Shift-e>" = "spawn --userscript qute-duck";  # New private Duck Address, copied

      # Windows
      "<Alt-n>" = "open -w";  # New window
      "<Alt-Shift-n>" = "open -p";  # New private window
      "<Alt-q>" = "close";  # Close this window

      # General
      "<Alt-x>" = "cmd-set-text :";  # Open the command line
      "<Alt-Return>" = "spawn --userscript matrix-runner";  # Open the runner: Bitwarden, passkeys, Duck Addresses, Dark Reader and other user script commands
      "<Alt-0>" = "config-source ;; greasemonkey-reload --quiet";  # Reload the qutebrowser config and user scripts

      # Workspaces
      "<Alt-1>" = "ws-essential 1";  # Go to Essential 1
      "<Alt-2>" = "ws-essential 2";  # Go to Essential 2
      "<Alt-3>" = "ws-essential 3";  # Go to Essential 3
      "<Alt-4>" = "ws-essential 4";  # Go to Essential 4
      "<Alt-5>" = "ws-essential 5";  # Go to Essential 5
      "<Alt-6>" = "ws-essential 6";  # Go to Essential 6
      "<Alt-7>" = "ws-essential 7";  # Go to Essential 7
      "<Alt-8>" = "ws-essential 8";  # Go to Essential 8
      "<Alt-9>" = "ws-essential -1";  # Go to the last Essential
      "<Ctrl-Alt-h>" = "ws-prev";  # Previous space
      "<Ctrl-Alt-l>" = "ws-next";  # Next space
      "<Ctrl-Alt-Shift-j>" = "ws-tab-space --follow -";  # Move this tab to the previous space, and go there
      "<Ctrl-Alt-Shift-k>" = "ws-tab-space --follow +";  # Move this tab to the next space, and go there
      "<Alt-Shift-s>" = "cmd-set-text -s :ws-switch";  # Show a space (asks which, by name)
      "<Alt-Shift-a>" = "cmd-set-text -s :ws-new";  # New space (asks for its name)
      "<Alt-Shift-f>" = "cmd-set-text -s :ws-tab-select";  # Find a tab in every space, unloaded ones too
      "<Alt-Shift-p>" = "ws-tab-essential";  # Add this tab to the Essentials, or take it out
      "<Alt-g>" = "cmd-set-text -s :ws-tab-folder";  # Pin this tab into a folder (asks which; Work/Docs makes both)
      "<Alt-Shift-g>" = "ws-folder-toggle";  # Open or close this tab's folder
      "<Alt-Shift-m>" = "cmd-set-text -s :ws-tab-space";  # Move this tab to another space
      "<Alt-e>" = "spawn --userscript matrix-containers tab";  # Open this tab again in another container, or a new temporary one (asks which)
      "<Alt-Shift-w>" = "ws-tab-unload";  # Unload this tab (it stays in the sidebar)
      "<Alt-a>" = "ws-sidebar";  # Show or hide the sidebar (the tabs)
      "<Ctrl-1>" = "ws-focus 1";  # Show space 1
      "<Ctrl-2>" = "ws-focus 2";  # Show space 2
      "<Ctrl-3>" = "ws-focus 3";  # Show space 3
      "<Ctrl-4>" = "ws-focus 4";  # Show space 4
      "<Ctrl-5>" = "ws-focus 5";  # Show space 5
      "<Ctrl-6>" = "ws-focus 6";  # Show space 6
      "<Ctrl-7>" = "ws-focus 7";  # Show space 7
      "<Ctrl-8>" = "ws-focus 8";  # Show space 8
      "<Ctrl-9>" = "ws-focus -1";  # Show the last space
    };
    insert = {
      # Tabs
      "<Alt-j>" = "ws-tab-next";  # Next awake tab (not the sleeping ones or the Essentials)
      "<Alt-k>" = "ws-tab-prev";  # Previous awake tab (not the sleeping ones or the Essentials)
      "<Ctrl-Tab>" = "ws-tab-recent";  # The tab used before this one; with Ctrl held, Tab again goes further back
      "<Ctrl-Shift-Tab>" = "ws-tab-recent --back";  # The same the other way (forward again through the tabs used last)

      # Workspaces
      "<Ctrl-Alt-j>" = "ws-cursor-next";  # Mark the next row in the sidebar (folders and sleeping tabs too)
      "<Ctrl-Alt-k>" = "ws-cursor-prev";  # Mark the previous row in the sidebar
      "<Ctrl-Alt-Return>" = "ws-cursor-open";  # Open the marked row: its tab, or open/close its folder

      # Tabs
      "<Alt-Shift-j>" = "ws-tab-move +";  # Move this tab a row down the sidebar (out of the pinned tabs at their end)
      "<Alt-Shift-k>" = "ws-tab-move -";  # Move this tab a row up the sidebar (into the pinned tabs at the top)
      "<Alt-t>" = "cmd-set-text -s :open -t";  # New tab (asks for the address)
      "<Alt-w>" = "tab-close";  # Close the current tab
      "<Alt-Shift-t>" = "undo";  # Reopen the last closed tab
      "<Alt-u>" = "ws-tab-reset";  # Take this pinned tab back to the page it was pinned on
      "<Alt-f>" = "cmd-set-text -s :tab-select";  # Fuzzy-find and jump to a tab
      "<Alt-p>" = "tab-pin";  # Pin or unpin the current tab
      "<Alt-m>" = "tab-mute";  # Mute or unmute the current tab

      # Page
      "<Alt-h>" = "back";  # Go back
      "<Alt-l>" = "forward";  # Go forward
      "<Alt-o>" = "cmd-set-text -s :open";  # Open an address in this tab
      "<Alt-Shift-o>" = "cmd-set-text :open {url:pretty}";  # Edit the current address
      "<Ctrl-l>" = "matrix-address-edit";  # Edit the address or the search, or type something new (opens in this tab)
      "<Alt-r>" = "reload";  # Reload the page
      "<Alt-Shift-r>" = "reload -f";  # Reload the page, skipping the cache
      "<Alt-s>" = "cmd-set-text /";  # Search the page
      "<Alt-y>" = "yank";  # Copy the page's address
      "<Alt-d>" = "jseval --quiet --world user darkReaderToggle()";  # Turn Dark Reader off or on for this site

      # Duck
      "<Alt-Shift-e>" = "spawn --userscript qute-duck insert";  # New private Duck Address, typed into the field and copied

      # Windows
      "<Alt-n>" = "open -w";  # New window
      "<Alt-Shift-n>" = "open -p";  # New private window
      "<Alt-q>" = "close";  # Close this window

      # General
      "<Alt-x>" = "cmd-set-text :";  # Open the command line
      "<Alt-Return>" = "spawn --userscript matrix-runner";  # Open the runner: Bitwarden, passkeys, Duck Addresses, Dark Reader and other user script commands
      "<Alt-0>" = "config-source ;; greasemonkey-reload --quiet";  # Reload the qutebrowser config and user scripts

      # Workspaces
      "<Alt-1>" = "ws-essential 1";  # Go to Essential 1
      "<Alt-2>" = "ws-essential 2";  # Go to Essential 2
      "<Alt-3>" = "ws-essential 3";  # Go to Essential 3
      "<Alt-4>" = "ws-essential 4";  # Go to Essential 4
      "<Alt-5>" = "ws-essential 5";  # Go to Essential 5
      "<Alt-6>" = "ws-essential 6";  # Go to Essential 6
      "<Alt-7>" = "ws-essential 7";  # Go to Essential 7
      "<Alt-8>" = "ws-essential 8";  # Go to Essential 8
      "<Alt-9>" = "ws-essential -1";  # Go to the last Essential
      "<Ctrl-Alt-h>" = "ws-prev";  # Previous space
      "<Ctrl-Alt-l>" = "ws-next";  # Next space
      "<Ctrl-Alt-Shift-j>" = "ws-tab-space --follow -";  # Move this tab to the previous space, and go there
      "<Ctrl-Alt-Shift-k>" = "ws-tab-space --follow +";  # Move this tab to the next space, and go there
      "<Alt-Shift-s>" = "cmd-set-text -s :ws-switch";  # Show a space (asks which, by name)
      "<Alt-Shift-a>" = "cmd-set-text -s :ws-new";  # New space (asks for its name)
      "<Alt-Shift-f>" = "cmd-set-text -s :ws-tab-select";  # Find a tab in every space, unloaded ones too
      "<Alt-Shift-p>" = "ws-tab-essential";  # Add this tab to the Essentials, or take it out
      "<Alt-g>" = "cmd-set-text -s :ws-tab-folder";  # Pin this tab into a folder (asks which; Work/Docs makes both)
      "<Alt-Shift-g>" = "ws-folder-toggle";  # Open or close this tab's folder
      "<Alt-Shift-m>" = "cmd-set-text -s :ws-tab-space";  # Move this tab to another space
      "<Alt-e>" = "spawn --userscript matrix-containers tab";  # Open this tab again in another container, or a new temporary one (asks which)
      "<Alt-Shift-w>" = "ws-tab-unload";  # Unload this tab (it stays in the sidebar)
      "<Alt-a>" = "ws-sidebar";  # Show or hide the sidebar (the tabs)
      "<Ctrl-1>" = "ws-focus 1";  # Show space 1
      "<Ctrl-2>" = "ws-focus 2";  # Show space 2
      "<Ctrl-3>" = "ws-focus 3";  # Show space 3
      "<Ctrl-4>" = "ws-focus 4";  # Show space 4
      "<Ctrl-5>" = "ws-focus 5";  # Show space 5
      "<Ctrl-6>" = "ws-focus 6";  # Show space 6
      "<Ctrl-7>" = "ws-focus 7";  # Show space 7
      "<Ctrl-8>" = "ws-focus 8";  # Show space 8
      "<Ctrl-9>" = "ws-focus -1";  # Show the last space
    };
  };

  # The Duck account from the vault (the host file's duckAccount: the
  # duckduckgo.com item). Its user may be a whole address and its token sit in
  # key or password; none yet makes qute-duck say how to get one.
  duckKey = cfg.duckAccount.key or cfg.duckAccount.password or "";
  duckAccount =
    if duckKey == "" then ""
    else pkgs.writeText "qute-duck-account.json" (builtins.toJSON {
      user = lib.removeSuffix "@duck.com" (cfg.duckAccount.user or cfg.duckAccount.mail or "");
      key = duckKey;
    });
  # The script the user scripts run in the page (`:jseval --file`): fills
  # forms, types into the focused field, reads a typed login.
  fillJs = pkgs.writeText "matrix-page-fill.js" (import ./page-fill.nix { });

  # Dark Reader and its helper in the page's world: a folder with both user
  # scripts (darkreader.nix).
  palette = import ../../theme/palette.nix;
  themeDir = "${config.xdg.configHome}/matrix/theme/current";
  darkReader = import ./darkreader.nix { inherit lib pkgs; inherit (palette) ui; };

  duck = pkgs.writers.writePython3Bin "qute-duck"
    { flakeIgnore = [ "E501" ]; }
    (import ./duck-script.nix {
      inherit fillJs;
      accountFile = duckAccount;
      vaultItem = "duckduckgo.com";   # the item the host file's duckAccount is
    });

  picker = "${config.programs.picker.package}/bin/matrix-picker";

  # The runner's list: the built-in commands, then the host's.
  runnerCommands = import ./runner-data.nix
    ++ lib.optionals toFct [
      { name = "Downloads by aria2c (fct): on"; command = "spawn --userscript matrix-download on"; }
      { name = "Downloads by aria2c (fct): off, qutebrowser downloads"; command = "spawn --userscript matrix-download off"; }
    ]
    ++ map (c: { inherit (c) name command; }) cfg.runnerCommands;

  # The other apps these use, when the host has them: fct's browser part
  # (apps/fct, as Zen's add-on uses it) and the path picker
  # (matrix/home/path-picker). Both by their place in the profile, as
  # the portal calls the picker: always the current one after a rebuild.
  fctBrowser = lib.attrByPath [ "programs" "fct" "browser" "enable" ] false config;
  toFct = cfg.fct && fctBrowser;
  usePicker = cfg.pathPicker && lib.hasAttrByPath [ "programs" "pathPicker" ] options;
  profileBin = "${config.home.profileDirectory}/bin";
  pathPickerBin = "${profileBin}/matrix-path-picker";

  download = pkgs.writers.writePython3Bin "matrix-download"
    { flakeIgnore = [ "E501" ]; }
    (import ./download-script.nix {
      picker = if usePicker then pathPickerBin else "";
      host = "${profileBin}/fct-browser-host";
      notify = "${pkgs.libnotify}/bin/notify-send";
    });

  # A userscript, linked into qutebrowser's userscripts folder below, so
  # `spawn --userscript <name>` finds it. `preamble` sets the variables the
  # script reads.
  userscript = name: preamble: script: runtimeInputs:
    "${pkgs.writeShellApplication {
      inherit name runtimeInputs;
      text = preamble + import script { };
    }}/bin/${name}";

  runner = userscript "matrix-runner" ''
    PICKER=${lib.escapeShellArg picker}
    NAMES=(${lib.escapeShellArgs (map (c: c.name) runnerCommands)})
    COMMANDS=(${lib.escapeShellArgs (map (c: c.command) runnerCommands)})
  '' ./runner-script.nix [ ];

  # The Bitwarden commands. cryptography signs with passkeys and makes them.
  bitwarden = pkgs.writers.writePython3Bin "matrix-bitwarden"
    {
      libraries = [ pkgs.python3Packages.cryptography ];
      flakeIgnore = [ "E501" ];
    }
    (import ./bitwarden-script.nix {
      inherit picker fillJs;
      duck = "${duck}/bin/qute-duck";
      zbarimg = "${pkgs.zbar}/bin/zbarimg";
      grim = "${pkgs.grim}/bin/grim";
    });
in
{
  # ../picker: the basic picker the runner (Alt+Enter) uses. ./workspaces:
  # Zen-like spaces, folders, pinned tabs and containers, in a sidebar.
  # ./adblock.nix: qutebrowser's own ad blocker, its lists and switches.
  # ./network-login.nix: the warning for networks that want a sign-in first.
  # ./routes: VPN and Tor, for a tab or for all of qutebrowser (its file
  # named, so the template generator finds the module of its options).
  imports = [ ../../theme ../picker ./workspaces ./adblock.nix ./network-login.nix ./routes/default.nix ];

  options.programs.qutebrowser = {
    runnerCommands = lib.mkOption {
      type = lib.types.listOf (lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "The line the runner lists.";
          };
          command = lib.mkOption {
            type = lib.types.str;
            description = "What it runs in qutebrowser, as on its command line (;; between several).";
          };
        };
      });
      default = [ ];
      example = lib.literalExpression ''
        [ { name = "Open this page in mpv"; command = "spawn --detach mpv {url}"; } ]
      '';
      description = ''
        More commands for the runner (Alt+Enter), after the built-in ones. Each
        one is the line the runner lists and the qutebrowser command it runs;
        {url}, {title} and the like are filled in, as on qutebrowser's own
        command line.
      '';
    };

    fct = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Hand downloads to fct, as Zen's fct add-on does: aria2c does them,
        with live progress in `fct status` and the bar. Where to save one is
        asked in the path picker (when downloads.location.prompt is on).
        Needs fct's browser part (apps/fct); without it qutebrowser downloads
        by itself. The runner turns it off and on again.
      '';
    };

    pathPicker = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Choose files for a page's file field ("upload") in the path picker
        (matrix/home/path-picker), when the host imports it. Where to save a
        download qutebrowser does itself (not handed to fct) is asked there
        too, instead of in qutebrowser's own prompt.
      '';
    };

    defaultBrowser = lib.mkOption {
      type = lib.types.bool;
      default = !lib.hasAttrByPath [ "programs" "zen" "package" ] options;
      defaultText = lib.literalExpression "true unless the Zen module is imported";
      description = ''
        Make qutebrowser the default browser, and start it at login instead of Zen.
        Web pages and http/https links open in it, BROWSER is qutebrowser, and
        the desktop starts it on workspace 10 (desktop/main/niri/general.nix).
      '';
    };

    autofill = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Open the vault's menus by themselves: when a login, sign-up,
        one-time code or payment card field is focused (a card's only when
        the vault has a card), when a page asks for a passkey, and
        when a login the vault does not have is sent (to save it). Off: they
        open from the runner (Alt+Enter) only.
      '';
    };

    duckAccount = lib.mkOption {
      type = lib.types.attrsOf lib.types.anything;
      default = { };
      description = ''
        The Duck account new Duck Addresses are made with.

        The vault item duckduckgo.com, whole: its user (or mail) and its token
        (key, else password). Empty: qute-duck says how to get one. Private:
        set it in the host file from the vault.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.all (c: c.name != "" && c.command != "" && !(lib.hasInfix "\n" (c.name + c.command))) runnerCommands;
        message = "programs.qutebrowser.runnerCommands: every runner command needs a name and a command, each on one line.";
      }
      {
        assertion = lib.allUnique (map (c: c.name) runnerCommands);
        message = "programs.qutebrowser.runnerCommands: two runner commands have the same name, and the runner would only ever run the first.";
      }
    ];

    programs.qutebrowser = {
      enable = true;
      # package: home-manager's own (pkgs.qutebrowser), which the host file
      # may set to a copy that goes through the VPN.
      # p / P open the clipboard (keyBindings above); a single key wins at
      # once in qutebrowser, so its pp, pP, Pp and PP could never be typed:
      # they go.
      keyBindings = lib.recursiveUpdate keyBindings {
        normal = lib.genAttrs [ "pp" "pP" "Pp" "PP" ] (_: null);
      };
      # The color of a page before it paints (and of an empty one): the
      # dark background, so loading is not a white flash (darkreader.nix does the rest).
      settings.colors.webpage.bg = palette.dark.ui.bg;
      # Search shortcuts: the first word picks the site, the rest is searched
      # there (`:open yy lofi`, Alt+O / Alt+T). Without one: DuckDuckGo.
      searchEngines = {
        DEFAULT = "https://duckduckgo.com/?q={}";
        yy = "https://www.youtube.com/results?search_query={}";
        gh = "https://github.com/search?q={}&type=repositories";
        nx = "https://search.nixos.org/packages?channel=unstable&query={}";
        nxo = "https://search.nixos.org/options?channel=unstable&query={}";
        rd = "https://www.reddit.com/search/?q={}";
        ps = "https://play.google.com/store/search?q={}&c=apps";
        fd = "https://search.f-droid.org/?q={}";
        iz = "https://apt.izzysoft.de/fdroid/index.php?repo=main&searchterm={}";
      };
      # The hook that opens the vault's menus when the page script asks.
      extraConfig = lib.mkMerge [
        ''
          import json
          from qutebrowser.misc import objects
          try:
              with open(${builtins.toJSON "${themeDir}/qutebrowser.json"}) as theme_file:
                  objects.matrix_colors = json.load(theme_file)
                  c.colors.webpage.bg = objects.matrix_colors["bg"]
          except (OSError, ValueError, KeyError):
              objects.matrix_colors = ${builtins.toJSON palette.dark.ui}
        ''
        (lib.mkIf cfg.autofill (import ./autofill-hook.nix { }))
        # Downloads to fct (11 above).
        (lib.mkIf toFct (import ./downloads-hook.nix { program = "${download}/bin/matrix-download"; }))
        # Where a download qutebrowser keeps is saved: asked in the path picker (12 above).
        (lib.mkIf usePicker (import ./download-picker-hook.nix { picker = pathPickerBin; }))
        # Ctrl+L: the address, or a search's words, selected to edit or replace.
        (import ./address-hook.nix { })
      ];
      # A page's file field opens the path picker (its portal entry point:
      # more than one, a folder, saving, the suggested path, the file to write
      # the picked paths to, which qutebrowser fills in for {}). The suggested
      # path may not be empty for qutebrowser: home, though the picker opens
      # where the last pick was.
      settings.fileselect = lib.mkIf usePicker {
        handler = "external";
        single_file.command = [ pathPickerBin "0" "0" "0" config.home.homeDirectory "{}" ];
        multiple_files.command = [ pathPickerBin "1" "0" "0" config.home.homeDirectory "{}" ];
        folder.command = [ pathPickerBin "0" "1" "0" config.home.homeDirectory "{}" ];
      };
    };

    # One file inside the greasemonkey folder, not home-manager's
    # programs.qutebrowser.greasemonkey: that links the whole folder, which
    # fails when qutebrowser has already made it as a real folder.
    programs.matrix-theme.templates = {
      "qutebrowser.json" = pkgs.writeText "qute-colors.json" (builtins.toJSON palette.ui);
      "qutebrowser.darkreader.user.js" = "${darkReader}/darkreader.user.js";
      "qutebrowser.passkey.user.js" = pkgs.writeText "passkey.user.js"
        (import ./passkey-shim.nix { inherit lib; inherit (palette) ui; });
    };
    xdg.configFile."qutebrowser/greasemonkey/darkreader.user.js".source =
      config.lib.file.mkOutOfStoreSymlink "${themeDir}/qutebrowser.darkreader.user.js";
    xdg.configFile."qutebrowser/greasemonkey/darkreader-proxy.user.js".source =
      "${darkReader}/darkreader-proxy.user.js";
    xdg.configFile."qutebrowser/greasemonkey/passkey.user.js".source =
      config.lib.file.mkOutOfStoreSymlink "${themeDir}/qutebrowser.passkey.user.js";
    xdg.configFile."qutebrowser/greasemonkey/matrix-autofill.user.js" = lib.mkIf cfg.autofill {
      text = import ./autofill-watch.nix { };
    };
    # A payment form inside another site's frame gets the card there
    # (Fill card with Bitwarden).
    xdg.configFile."qutebrowser/greasemonkey/matrix-card-frame.user.js".text =
      import ./card-frame.nix { cardFill = import ./card-fill.nix { }; };

    # Userscripts the same way, one file each, where `spawn --userscript
    # <name>` finds them. qute-duck: Alt+Shift+e runs it, and `qute-duck login` in a
    # terminal gets the token.
    xdg.configFile."qutebrowser/userscripts/qute-duck".source = "${duck}/bin/qute-duck";
    xdg.configFile."qutebrowser/userscripts/matrix-runner".source = runner;
    xdg.configFile."qutebrowser/userscripts/matrix-bitwarden".source = "${bitwarden}/bin/matrix-bitwarden";
    # The default browser (defaultBrowser): pages, links and $BROWSER. Zen
    # sets the same with lib.mkDefault, so this wins when both are imported.
    xdg.mimeApps = lib.mkIf cfg.defaultBrowser {
      enable = true;
      defaultApplications = lib.genAttrs [
        "text/html"
        "text/xml"
        "application/xhtml+xml"
        "x-scheme-handler/http"
        "x-scheme-handler/https"
      ] (_: "org.qutebrowser.qutebrowser.desktop");
    };
    home.sessionVariables = lib.mkIf cfg.defaultBrowser { BROWSER = "qutebrowser"; };

    xdg.configFile."qutebrowser/userscripts/matrix-download" = lib.mkIf toFct {
      source = "${download}/bin/matrix-download";
    };

    home.packages = with pkgs; [
      duck
      python3Packages.pyyaml
      python3Packages.watchdog
      python3Packages.requests
    ];
  };
}
