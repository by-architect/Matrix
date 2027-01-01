# TEMPLATE — the starting point for a new user app (home-manager).
#
# How to use it:
#   1. Copy to modules/home-manager/apps/<app>/default.nix.
#   2. Replace <app>, and keep what applies.
#   3. Import it in the hosts that want it, in the main user's home-manager:
#        home-manager.users.${user}.imports = [ ../../modules/home-manager/apps/<app> ];
#
# Zen opens links and starts at login when both browsers are imported.
#   imports = [ ../../modules/home-manager/apps/zen ../../modules/home-manager/apps/qutebrowser ];
# Quit Zen and run zen-qute-shortcuts to apply matching qutebrowser keys.
# This creates customKeys.json on first use. Check about:keyboard after restarting Zen.
# To retry just that step from the checkout, use python3 scripts/zen-cloud-start.py --shortcuts-only.
# Set programs.qutebrowser.defaultBrowser = true; to prefer qutebrowser.
#
# For Codex, pass pkgs-unstable through Home Manager's extraSpecialArgs.
#   imports = [ ../../modules/home-manager/apps/codex ../../modules/home-manager/apps/nvim ];
#   programs.codex.cliproxyapi.url = "http://localhost:8017/v1";
# Run codex-direct login once, then codex-direct to use ChatGPT without the server.
# Import ../../profiles/home/cli-base.nix for claude-direct with a Claude subscription.
# In Matrix tmux, press Esc then Shift+H for full-screen Command Center.
# Shift+L returns to the draft. Outside tmux, use F6 and Esc.
# Alt+Enter focuses a pending question. Press Ctrl+G to open the draft
# in Neovim, then Vj"+y to copy two lines to the desktop clipboard.
#
# The base terminal profile includes Vim. To install it separately, use
#   imports = [ ../../modules/home-manager/apps/vim ];
# Type "+y after selecting text or "+yy to copy the current line.
#
#   imports = [ ../../modules/home-manager/apps/tmux ];
# Alt+O splits right, Alt+B splits down and Alt+T opens a window. Hold Shift
# to copy the focused pane's directory and exported variables. Alt+H moves back.
# Arrows point into the focused pane. The box left of the clock shows the short hostname.
# With Matrix zsh, Alt+0 reloads tmux and rereads .zshrc at each open prompt.
#
# Switch profiles with `matrix theme apply salt` or `matrix theme --pick`.
# In an app's default.nix, register a template for settings that can change
# without rebuilding. Keep keys and other fixed settings in the main config.
#   imports = [ ../../theme ];
#   config.programs.matrix-theme.templates."example.conf" =
#     pkgs.writeText "example-colors" "background=@ui.bg@";
# Have the app include ${config.xdg.configHome}/matrix/theme/current/example.conf.
# The first part of the file name selects the profile's "modules.example" overrides.
#
# Nothing imports this file, so it cannot switch on by accident. At the end:
# every option of every existing user app.
#
# An app is something the user runs. Something that runs FOR the user on a
# timer or in the background is a service, in modules/home-manager/services
# with systemd.user.services; a service is imported the same way.
#
# Rules every app follows:
#   - No `enable`: importing the app turns it on. A host that does not want
#     it does not import it.
#   - It works as soon as it is imported. Anything a host may change is an
#     option with a default; paths start from the user's home
#     (config.home.homeDirectory, xdg, home.projectsDirectory), never from a
#     user name written in. Only what cannot be guessed (a server's address)
#     has no default, and the header's "Use it" line says so.
#   - Options live at programs.<app>, next to home-manager's own options of
#     that name (it has programs.vdirsyncer, programs.khal, …). Never declare
#     one it already has there (the build stops with "already declared"):
#     use its own instead, as the vdirsyncer app uses programs.vdirsyncer.package.
#   - Nothing about one host: no host name, user name or address in the
#     module. Those come from the host file (from the vault).
#   - No helper files: an app uses nothing from matrix/helpers. What it needs
#     from outside is an option the host file sets, working it out with a
#     helper when it must.
#   - Reading another app's settings: that app may not be imported. Check
#     for one of ITS OWN options (home-manager may have the same name):
#     lib.hasAttrByPath [ "programs" "<other>" "<its option>" ] options, and
#     fall back to a default. An app it cannot work without, it imports.
#   - Config files are written from Nix, never copied from a running app: a
#     copied profile carries its state (this repo once published 143 MB of
#     mail that way).
#   - home.file makes READ-ONLY links into the Nix store. A file the app
#     rewrites itself (a profile, a database) needs the activation step below.
#   - An app installs its `package` option (home-manager's own, where it
#     has one): the host routes a Chromium or Electron app through the DPI
#     proxy by setting a copy there, with one line
#     (matrix/helpers/app-network-helper.nix):
#       programs.<app>.package = appNetwork.wrap { proxy = true; } pkgs.<app>;
{ config, pkgs, lib, ... }:

let
  cfg = config.programs.<app>;

  # The app's config, written from the options below.
  configFile = pkgs.writeText "<app>.conf" ''
    theme = ${cfg.theme}
  '';
in
{
  options.programs.<app> = {
    package = lib.mkOption {                # which build of the app to install
      type = lib.types.package;
      default = pkgs.<app>;
      defaultText = lib.literalExpression "pkgs.<app>";
      description = "The <app> package to install; a host may set a copy that uses the DPI proxy.";
    };

    theme = lib.mkOption {                  # any setting a host may change
      type = lib.types.str;
      default = "dark";
      description = "Colour theme for <app>.";
    };

    dataPath = lib.mkOption {               # a path: from the user's home, so it works for any user
      type = lib.types.str;
      default = "${config.xdg.dataHome}/<app>";
      defaultText = lib.literalExpression ''"''${config.xdg.dataHome}/<app>"'';
      description = "Folder <app> keeps its data in.";
    };
  };

  config = {
    home.packages = [ cfg.package ];                                   # install it (the host's copy, when it sets one)
    home.file.".config/<app>/<app>.conf".source = configFile;          # read-only config

    # For a file the app writes itself: copy it once, never overwrite.
    # home.activation.<app>Seed =
    #   lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    #     if [ ! -e "$HOME/.config/<app>/state.json" ]; then
    #       $DRY_RUN_CMD install -Dm 644 ${configFile} "$HOME/.config/<app>/state.json"
    #     fi
    #   '';
  };
}

# ==== BEGIN GENERATED OPTION LIST (scripts/gen-template.sh) ====
#
# Every user app (modules/home-manager/apps) and its settings, with their defaults and what they do.
# A module is on once a host imports it (the path in its header); a setting
# is written in that host only to change it. templates/TEMPLATE.nix shows them
# all in place.
#
# ---- modules/home-manager/apps/anythingllm -----------------------------
# The AnythingLLM desktop app (an AI chat app)
# programs.anythingllm.package = <the AnythingLLM AppImage, wrapped to run on NixOS>;  # The AnythingLLM build; a host may set a copy that uses the DPI proxy
#
# ---- modules/home-manager/apps/codex -----------------------------------
# OpenAI's Codex in the terminal, through <host>'s CLIProxyAPI
# programs.codex.cliproxyapi.apiKey = "";                 # CLIProxyAPI's client key (services.cliproxyapi.apiKey on its machine);…
# programs.codex.cliproxyapi.model = "gpt-6.3-astra";     # The model Codex starts with: one CLIProxyAPI lists (GET <url>/models)
# programs.codex.cliproxyapi.url = …;                     # CLIProxyAPI's OpenAI-style address, which Codex sends every request to.…
#
# ---- modules/home-manager/apps/deemix ----------------------------------
# A command-line music downloader for Deezer
# programs.deemix.arl = …;                                # The Deezer login cookie (ARL) deemix signs in with, when enable is on
# programs.deemix.enable = false;                         # Turn on the deemix command, with its Deezer login cookie in ~/.config/deemix
# programs.deemix.package = <deemix, with deezer-py patched to download again>;  # The deemix this module installs, and other modules (storage-manager) run
#
# ---- modules/home-manager/apps/discord ---------------------------------
# The Discord desktop app, reaching Discord the way the host file says
#
# ---- modules/home-manager/apps/ghostty ---------------------------------
# The Ghostty terminal, with its colors and key binds
#
# ---- modules/home-manager/apps/git -------------------------------------
# git, with your name and email and a few safe defaults
# programs.git.allowedSigningKey = …;                     # The main SSH key's public half, whose signatures git trusts under your email
#
# ---- modules/home-manager/apps/glab ------------------------------------
# The GitLab command line, logged in with the token the host file gives
# programs.glab.host = "gitlab.com";                      # The GitLab server glab logs in to, by its host name
# programs.glab.package = pkgs.glab;                      # The glab package to install; a host may set its own copy
# programs.glab.token = "";                               # The Personal Access Token (scope: api) glab logs in with; empty writes no…
#
# ---- modules/home-manager/apps/jetbrains -------------------------------
# The JetBrains Toolbox, with Vim keys for its IDEs
# programs.jetbrains.package = pkgs.jetbrains-toolbox;    # The JetBrains Toolbox to install; a host may set its own copy
#
# ---- modules/home-manager/apps/kdeconnect ------------------------------
# KDE Connect, the link between this machine and the phone
# programs.kdeconnect.certificate = …;                    # This machine's KDE Connect certificate (certificate.pem)
# programs.kdeconnect.configText = …;                     # KDE Connect's own config file (this machine's name and settings)
# programs.kdeconnect.openFirewall = true;                # Open ports 1714-1764 so the phone can find and reach this machine
# programs.kdeconnect.privateKey = …;                     # This machine's KDE Connect private key (privateKey.pem)
# programs.kdeconnect.trustedDevices = …;                 # The devices this machine is paired with (KDE Connect's trusted_devices file)
#
# ---- modules/home-manager/apps/khal ------------------------------------
# A calendar in the terminal, reading the calendars vdirsyncer syncs
# programs.khal.calendarName = "nextcloud";               # A label for the calendar group in khal's config; cosmetic only
# programs.khal.calendarPath = <vdirsyncer's calendarPath when the vdirsyncer app is imported, otherwise "${config.xdg.dataHome}/calendars">;  # The folder khal reads events from
# programs.khal.dbPath = …;                               # Path to khal's own sqlite cache of parsed events
# programs.khal.defaultCollection = "personal";           # The calendar khal new uses when none is given
# programs.khal.timezone = <the system time zone (time.timeZone), else "UTC">;  # Time zone for events, e.g. "Europe/Istanbul"
#
# ---- modules/home-manager/apps/lmms ------------------------------------
# The LMMS music studio, sharp on the Wayland desktop
#
# ---- modules/home-manager/apps/mpd -------------------------------------
# The MPD music player daemon, running on this machine
# programs.mpd.musicDirectory = …;                        # Where the music library lives
# programs.mpd.port = 6600;                               # Port MPD listens on, bound to localhost
#
# ---- modules/home-manager/apps/nvim ------------------------------------
# Neovim, with this repo's config, theme and language tools
#
# ---- modules/home-manager/apps/picker ----------------------------------
# The basic picker: pick one line from a list, in a small menu
# programs.picker.command = [ "${pkgs.fuzzel}/bin/fuzzel" "--dmenu" "--prompt={prompt}" "--placeholder={placeholder}" … ];  # The menu the picker shows, as a program and its arguments
# programs.picker.inputCommand = [ "${pkgs.fuzzel}/bin/fuzzel" "--dmenu" "--prompt-only={prompt}" "--placeholder={placeholder}" … ];  # The menu that asks for a line of text (matrix-picker --input), as a…
# programs.picker.passwordArgs = [ "--password" ];        # What inputCommand gets added to hide the text while it is typed…
#
# ---- modules/home-manager/apps/python ----------------------------------
# A Python environment; each file here is one
#
# ---- modules/home-manager/apps/qutebrowser -----------------------------
# A keyboard-driven web browser, with this repo's config
# programs.qutebrowser.adblock.hideElements = true;       # Hide the parts of pages the lists name as ads (element hiding)
# programs.qutebrowser.adblock.lists = <uBlock Origin's default lists (EasyList, EasyPrivacy, Peter Lowe's, and its own Ads, Privacy, Badware risks, Quick fixes and Unbreak), and HaGeZi's Multi PRO mini>;  # Filter lists to block with, as web addresses of ABP-style .txt lists
# programs.qutebrowser.adblock.updateDays = 2;            # Days the lists may age before qutebrowser is asked to download them again
# programs.qutebrowser.adblock.youtube = true;            # Take the ads out of YouTube's videos and hide its ad shelves and banners
# programs.qutebrowser.networkLogin = true;               # While qutebrowser runs, warn when the network this machine joined wants a…
# programs.qutebrowser.routes.enable = true;              # VPN and Tor in qutebrowser, for one tab or for all of it, from the runner…
# programs.qutebrowser.routes.fallbackDns = [ "1.1.1.1" "9.9.9.9" ];  # DNS servers asked through a VPN that names none of its own
# programs.qutebrowser.routes.logins = { };               # The user name and password of each VPN that asks for them, by the name of…
#   each named entry has:
#     password = …;                                       # The VPN's password
#     user = …;                                           # The VPN's user name
# programs.qutebrowser.routes.ovpnFiles = { };            # Files linked into ovpnFolder, by name: the .ovpn files and what they need…
# programs.qutebrowser.routes.ovpnFolder = "${config.xdg.dataHome}/qutebrowser/ovpn";  # Where the VPNs are: one OpenVPN .ovpn file each, named in the runner as…
# programs.qutebrowser.routes.port = 9909;                # The port of matrix-qute-route on 127.0.0.1 (qutebrowser's content.proxy)
# programs.qutebrowser.routes.strictWebRTC = false;       # Keep WebRTC's UDP off every page, not only the ones that go through a VPN…
#
# ---- modules/home-manager/apps/rclone ----------------------------------
# The rclone cloud storage tool, with your accounts set up
# programs.rclone.sections = [ ];                         # The sections of rclone.conf: each account, and each group's union
#   each entry has:
#     plainPass = false;                                  # Its pass is plain (from the vault), and obscured when copied into place
#     settings = …;                                       # The remote's settings (type, user, pass, …), each written as key = value
#     title = …;                                          # The remote's name, the section's [title]
#
# ---- modules/home-manager/apps/rmpc ------------------------------------
# A music player in the terminal, for an MPD here or on another host
# programs.rmpc.address = "";                             # The address of host, the machine that runs MPD: its Tailscale address
# programs.rmpc.host = "";                                # The machine that runs MPD, by its name; its address is address
# programs.rmpc.port = 6600;                              # Port the MPD listens on
#
# ---- modules/home-manager/apps/thunderbird -----------------------------
# The Thunderbird mail app
#
# ---- modules/home-manager/apps/tmux ------------------------------------
# The terminal multiplexer, with this repo's keys, colors and plugins
# programs.tmux.restorePrograms = [ … ];                  # Programs started again in their pane when sessions are restored
# programs.tmux.saveIntervalMinutes = 1;                  # Minutes between automatic saves of every tmux session
#
# ---- modules/home-manager/apps/todoman ---------------------------------
# The `todo` task list in the terminal
# programs.todoman.cachePath = …;                         # Where todoman keeps its task cache (an SQLite file)
# programs.todoman.calendarPath = <vdirsyncer's calendarPath when the vdirsyncer app is imported, otherwise "${config.xdg.dataHome}/calendars">;  # Folder todoman reads tasks from
# programs.todoman.dateFormat = "%Y-%m-%d";               # How dates are shown, as a strftime format
# programs.todoman.defaultCommand = "list";               # What todo does when run with no subcommand
# programs.todoman.defaultList = "main";                  # The list new tasks go to when no list is named
# programs.todoman.humanize = false;                      # Show due dates as "in 3 days" instead of a fixed date
# programs.todoman.timeFormat = "%H:%M";                  # How times are shown, as a strftime format
#
# ---- modules/home-manager/apps/vdirsyncer ------------------------------
# Keeps a local copy of the Nextcloud calendars and tasks
# programs.vdirsyncer.calendarPath = …;                   # Local folder the calendars are synced into
# programs.vdirsyncer.nextcloudPassword = null;           # Nextcloud app password, written in plaintext into the Nix store
# programs.vdirsyncer.nextcloudUrl = …;                   # The Nextcloud CalDAV address, ending in /remote.php/dav/
# programs.vdirsyncer.nextcloudUser = "";                 # Nextcloud user name to log in as
# programs.vdirsyncer.statePath = …;                      # Where vdirsyncer keeps its sync state between runs
#
# ---- modules/home-manager/apps/vim -------------------------------------
# Vim with clipboard shortcuts for selections and lines
#
# ---- modules/home-manager/apps/wezterm ---------------------------------
# The WezTerm terminal
#
# ---- modules/home-manager/apps/zen -------------------------------------
# The default web browser for the desktop, links and web pages
# programs.zen.package = <Zen from the zen-browser flake input; with fct's browser part on, the build that installs fct's add-on>;  # The Zen build to install; a host may set its own copy
#
# ==== END GENERATED OPTION LIST ====
