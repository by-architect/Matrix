# pathPicker — a keyboard file picker, fullscreen in a terminal, in place of
# the GTK file dialog.
#
# How it works:
#   1. Apps ask the desktop for a file through xdg-desktop-portal.
#   2. The system desktop module installs the termfilechooser backend and
#      tells the portal to use it for file dialogs.
#   3. This file points that backend at `matrix-path-picker` (the script in
#      path-picker-script.nix), which opens a fullscreen Ghostty window
#      running the picker: the Rust program in path-picker/ (built by
#      path-picker/package.nix). GTK and Qt 6 apps are told to use the portal.
#   4. Typing searches every path below the current folder, fuzzily:
#      "docmy" finds Documents/myfile. The walk starts when the dialog opens
#      and fills in as it goes; no index and no service, nothing runs while
#      no dialog is open. Of two equally good matches the nearer comes first.
#   5. What the dialog was opened for is a task in the Tasks panel (a save
#      is two: choose the folder, then name the file in the bottom field).
#      Moving, copying, renaming, … add their own tasks; enter does the
#      current one, and the picker closes when the last one is done.
#      A copy, move or delete runs on its own (a systemd user service,
#      matrix-path-picker-job-*): closing the window does not stop it, the
#      next picker shows it running (or how it ended meanwhile), and only
#      ctrl+c on its task cancels it. One that ends while no picker is open
#      says so in a notification. fct logs each of them, and the renames,
#      like a cp or an mv, with paths on other machines as
#      "mjolnir:/home/riley/…": `fct log commands`, `fct status`.
#   6. The right side previews the focused entry: pictures, video and audio
#      (3 s from the start, 6 from the middle, 3 from the end), the text of
#      documents and PDFs, what is inside archives and torrents, an app's
#      icon, version and signing certificate, folders as `ll` lists them.
#      alt+b puts a second list there instead: tab goes between the two,
#      and alt+c / alt+m copy and move straight into the other one's folder.
#   7. Every machine of the Matrix is a place too (alt+e goes to the
#      next one, the Machines panel shows which answer): its whole disk is
#      mounted over SSH (sshfs) into $XDG_RUNTIME_DIR/matrix-path-picker/,
#      it opens in its home and going up reaches its "/". A search there
#      runs `find` on that machine. A phone goes the fastest way it is
#      connected, through adb whenever adb reaches it: adb on the USB cable,
#      else adb over the network (adbPort), else SSH (the panel says "usb",
#      "adb" or nothing). adb's user reads its shared storage and SD card,
#      which the SSH login may not, and over the cable SSH would go through
#      adb anyway. Plugged in while open another way, it switches to the
#      cable by itself (not while a copy uses it). A path picked on another
#      machine is handed to the app as its place in that mount, which
#      stays after the dialog closes.
#   8. alt+p lists what is plugged into every machine at once: USB drives,
#      phones with USB debugging (adb, opened with adbfs) or in file
#      transfer mode (MTP, jmtpfs), the phone's SD card, and this machine's
#      other mounts. Each device once, the fastest way it is connected.
#      Copies and moves to, from and between phones on adb go with adb's
#      own transfer (what adb push and pull use), not through adbfs: a
#      folder from one phone streams to the other through here, and on one
#      phone the phone copies or moves by itself. Big files on a phone are
#      not opened for a preview (adbfs would copy them here whole first).
#   9. alt+t shows tiles instead of a list; pictures, videos, songs and
#      PDFs show their thumbnails, made as they come on screen and kept in
#      ~/.cache/matrix-path-picker/thumbnails.
#  10. The Places panel (alt+⇧s to search and manage it) holds the aliases.
#      Sort order, hidden files, preview, sound, tiles, two lists, the
#      aliases and the last pick are remembered in
#      ~/.local/state/matrix-path-picker/.
#  11. A dialog opens where the last pick was: a file in its folder, in
#      focus; a pick on another machine opens that machine first. Until
#      something is picked, or when the last pick is gone, it opens at
#      startPath (null: where the app asks). Run by hand in a terminal, it
#      starts in the shell's folder.
#
# Keys (all of them are listed in the picker's Shortcuts panel):
#   enter         the current task: open the file, choose the folder, move
#                 or copy into it · alt+enter: the same with the folder shown
#   alt+j/k       down / up · alt+l open the folder · alt+h up one folder
#   alt+e / alt+⇧e  the next machine / the one before
#   alt+m/c/r/d   move, copy, rename, delete (to the trash) · alt+n new folder
#   alt+a         select (then actions use all the selected) · alt+⇧j/k/d/x
#                 move in, unselect, clear the selection
#   alt+s         add the folder to the places as an alias ("h words" then
#                 searches in alias h)
#   alt+⇧s        the places: the aliases (type to narrow, alt+r rename,
#                 alt+d delete) · alt+p devices of every machine
#   alt+t tiles · alt+b two lists · tab the other list · alt+y copy the path
#   ctrl+j/k      look through the tasks · ctrl+enter switch · ctrl+c cancel
#                 (a copy too, even one an earlier picker started)
#   alt+. hidden · alt+o/i sort · alt+v preview · alt+u sound · alt+g shortcuts
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/path-picker ];
#              (the system desktop module routes "open file" dialogs to it)
#              Pass the flake inputs through home-manager.extraSpecialArgs for inputs.phone-mounts.
{ config, options, pkgs, lib, inputs, osConfig ? { }, ... }:
let
  cfg = config.programs.pathPicker;
  home = config.home.homeDirectory;

  # This machine and every machine it may reach (their vault notes, by access:
  # matrix.machine.access in its host file): a main machine opens a test phone too, a test
  # machine none of yours; those on the open internet when it
  # reaches all.
  thisHost = osConfig.networking.hostName or "";
  net = (import ../../helpers/network-helper.nix { }).forHost thisHost;
  allMachines = lib.filterAttrs (name: _: name == thisHost || net.canReach thisHost name) (net.hosts // net.publicHosts);
  machines = lib.mapAttrsToList
    (name: h: {
      inherit name;
      inherit (h) description user public;
      address = h.ip;
      port = h.sshPort;
      # A phone has none in secrets: it is asked when it opens (its shared
      # storage, when the SSH login may read it, else that login's home).
      home = if h.home == null then "" else h.home;
      android = h.system == "android";
      adbPort = if h.system == "android" then cfg.adbPort else 0;
    })
    (lib.filterAttrs (name: _: builtins.elem name cfg.machines) allMachines);

  # The two phone mounts still use libfuse 2. It looks up fusermount on
  # PATH. NixOS 26.11 provides only the compatible fusermount3 helper.
  phoneMounts = inputs.phone-mounts.legacyPackages.${pkgs.stdenv.hostPlatform.system};
  fusermount = pkgs.writeShellScriptBin "fusermount" ''
    exec fusermount3 "$@"
  '';
  # Keep using the adb on PATH so Android Studio's server stays running.
  adbfs = phoneMounts.adbfs-rootless.overrideAttrs { postPatch = ""; };

  # The path picker's colors (dark).
  colors = {
    accent = "#4aa5f0";
    accentAlt = "#4dc4ff";
    bg = "#232324";
    bgAlt = "#1a1a1a";
    border = "#3a3d45";
    borderDim = "#2a2a2a";
    cursor = "#2a7a7a";
    error = "#e05561";
    fg = "#c6c6c6";
    fgDim = "#8a8d95";
    fgMuted = "#4f5666";
    info = "#42b3c2";
    selectionBg = "#4a4d56";
    selectionFg = "#c6c6c6";
    success = "#8cc265";
    surface = "#2a2a2a";
    surfaceAlt = "#33363e";
    warning = "#d18f52";
  };

  # "~/x" becomes the full path here, so the picker never sees a tilde.
  expandHome = p:
    if p == "~" then home
    else if lib.hasPrefix "~/" p then home + lib.removePrefix "~" p
    else p;

  picker = pkgs.callPackage ./package.nix { };

  # Is fct imported for this user? Then deletes go through its rm (same
  # trash, same log), and copies, moves and renames are logged with its own.
  fctOn = lib.hasAttrByPath [ "programs" "fct" "logPath" ] options;

  # Settings are built into a file in the store, not read from the
  # environment: a service started over D-Bus gets an unpredictable one.
  configFile = pkgs.writeText "matrix-path-picker.json" (builtins.toJSON {
    startPath = if cfg.startPath == null then null else expandHome cfg.startPath;
    inherit (cfg) maxDepth maxResults excludeDirs;
    excludePaths = map expandHome cfg.excludePaths;
    aliases = lib.mapAttrs (_: expandHome) cfg.aliases;
    # Delete goes through fct-rm when the fct app is imported: same trash, same log, and
    # `fct trash restore` brings it back. Otherwise `gio trash`.
    trashCommand = lib.optionals fctOn
      [ "${config.home.profileDirectory}/bin/fct-rm" "-r" "-f" "--" ];
    # The journal tag and history file fct's own wrappers write to
    # (apps/fct/lib.nix), so `fct log` and the bar show the picker's
    # copies and moves with the rest.
    fct = if fctOn then { tag = "matrix-fct"; logPath = config.programs.fct.logPath; } else null;
    inherit machines;
    thisMachine = osConfig.networking.hostName or "";
    theme = colors;
  });

  pathPicker = pkgs.writeShellApplication {
    name = "matrix-path-picker";
    runtimeInputs = with pkgs; [
      picker # the picker itself (matrix-path-picker-tui)
      ffmpeg # video frames, covers, waveforms; ffprobe for what is in a file
      mpv # the sound of a previewed song or video
      imagemagick # HEIC, AVIF, JPEG XL, camera raw, PSD; font samples
      librsvg # rsvg-convert: SVG
      poppler-utils # pdfinfo, pdftotext, pdftoppm
      catdoc # old Word, Excel and PowerPoint files
      p7zip # 7z, rar, iso, deb, rpm, … listed like `ll` lists them
      gzip
      bzip2
      xz
      zstd
      lz4 # the tar.* compressors
      aapt # aapt2: an APK's name, version and icon
      eza # folders previewed as `ll` shows them
      bat # colored text and code
      sqlite # SQLite tables
      fontconfig # fc-scan: font names
      file # what an unknown file is
      util-linux # lsblk and findmnt: the drives, and how each is mounted
      udisks # udisksctl: mounting them
      openssh # the other machines: their mounts, searches and devices
      sshfs # each machine's disk, mounted here
      fusermount
      adbfs # a phone with USB debugging, as a folder
      phoneMounts.jmtpfs # a phone in file transfer mode (MTP), as a folder
      glib # gio trash, when fct is off
      wl-clipboard # alt+y copies the path
      libnotify # notify-send, for the errors nobody would otherwise see
      systemd # systemd-run: a copy runs as its own service, so it outlives the window
      coreutils
      gnused
    ];
    text = import ./path-picker-script.nix {
      inherit lib configFile;
      inherit (cfg) terminal;
      # After yours on PATH: Android Studio's adb stays the one used.
      fallbackPath = lib.makeBinPath [ pkgs.android-tools ];
    };
  };

  # super+e: the picker as a launcher, opening what you pick.
  pathOpener = pkgs.writeShellApplication {
    name = "matrix-path-opener";
    runtimeInputs = [ pathPicker pkgs.util-linux pkgs.coreutils pkgs.jq ];
    text = import ./path-opener-script.nix {
      inherit lib;
      inherit (cfg) terminal;
      xdgOpen = "${pkgs.xdg-utils}/bin/xdg-open";
    };
  };
in
{
  options.programs.pathPicker = {
    startPath = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/home/sam";
      description = ''
        Where a dialog opens until something is picked, whatever the app
        asked for.

        After that, each dialog opens where the last pick was (a file in its
        folder, in focus), and here only when that is gone. Null follows the
        app's suggestion (often ~/Downloads). A save dialog still keeps the
        file name the app suggested.
      '';
    };

    maxResults = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1500;
      description = ''
        The most matches one search lists.

        They are the best ones: type more letters rather than scroll.
      '';
    };

    maxDepth = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      example = 6;
      description = ''
        How many folder levels below the current one a search goes.

        Null means no limit.
      '';
    };

    excludeDirs = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ".git" "node_modules" ".cache" ".direnv" "__pycache__" ".venv" "result" ];
      example = [ ".git" ];
      description = ''
        Names left out of every search.

        They are globs, matched against each file and folder name.
      '';
    };

    excludePaths = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "~/Backups" "~/Opt" ];
      description = ''
        Whole folders that searches leave out.

        Big trees whose names are never what you look for (backups, SDKs,
        package caches). Opening the folder that holds one still lists it,
        and a search started inside one does look there. `~/` is home.
      '';
    };

    aliases = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { h = "~"; p = "~/Projects"; m = "mjolnir:~/Music"; };
      description = ''
        Short names for folders: typing "p matrix" searches ~/Projects.

        The picker adds the ones made with alt+s to these. `~/` is home;
        "machine:/path" (or "machine:~/path") is a folder on another machine.
      '';
    };

    adbPort = lib.mkOption {
      type = lib.types.port;
      default = 5555;
      description = ''
        The port your phones listen for adb on over the network.

        The same as android.adb.port in each phone's host file. A phone
        that is not on the USB cable opens through adb over the network
        on this port when it answers there, else over SSH. 0 means never
        over the network.
      '';
    };

    machines = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.attrNames allMachines;
      defaultText = lib.literalExpression "this host, and every host of the Matrix it may reach (matrix.machine.access)";
      example = [ "mjolnir" "logos" ];
      description = ''
        The machines the picker opens, by name (hosts/<name>).

        alt+e goes from one to the next; each is mounted over SSH when it is
        first opened. This machine is always one of them. The trusted ones
        come first, the ones on the open internet ("public": true) last.
      '';
    };

    terminal = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "${pkgs.ghostty}/bin/ghostty"
        # Its own process: otherwise Ghostty hands the window to the
        # running instance and returns at once, and the dialog would end.
        "--gtk-single-instance=false"
        "--class=matrix.path-picker"   # the Hyprland rule below matches this
        "--title=Pick a file"
        # Keys the picker uses that Ghostty would otherwise take: ctrl+enter
        # (fullscreen) switches tasks, shift+↑/↓ (selection) scroll the
        # preview.
        "--keybind=ctrl+enter=unbind"
        "--keybind=shift+arrow_up=unbind"
        "--keybind=shift+arrow_down=unbind"
        "-e"
      ];
      defaultText = lib.literalExpression ''[ "''${pkgs.ghostty}/bin/ghostty" "--gtk-single-instance=false" "--class=matrix.path-picker" … "-e" ]'';
      description = ''
        The terminal command the picker runs in, ending in its "run this" flag.

        It must wait until the picker closes, and should speak the kitty
        graphics and keyboard protocols (pictures, ctrl+enter). The window
        class should stay matrix.path-picker, which Hyprland makes fullscreen.
      '';
    };
  };

  config = {
    # Also on PATH, to pick in any terminal (it prints what you choose):
    #   matrix-path-picker | xargs -r -d '\n' -n1 xdg-open
    #   matrix-path-picker --mode save --suggested ~/new.txt
    home.packages = [ pathPicker pathOpener ];

    # default_dir is used when the app suggests no folder; the picker opens
    # where the last pick was, or at startPath, in any case.
    # create_help_file=0 stops a readme file being dropped into the folder
    # being browsed.
    #
    # cmd is the picker's place in the user profile, not its store path: the
    # portal reads this file only when it starts (at login), so a store path
    # kept every dialog on the old picker after a rebuild until the portal
    # was restarted. The profile path always leads to the current one.
    xdg.configFile."xdg-desktop-portal-termfilechooser/config".text = ''
      [filechooser]
      cmd=${config.home.profileDirectory}/bin/matrix-path-picker
      default_dir=${if cfg.startPath == null then home else expandHome cfg.startPath}
      open_mode=default
      save_mode=suggested
      create_help_file=0
    '';

    wayland.windowManager.hyprland.settings = {
      # Most apps only use the portal when told to: GTK 3 needs
      # GTK_USE_PORTAL=1, GTK 4 needs GDK_DEBUG=portals. Set on Hyprland's env
      # list so every app it starts gets them (joined with hyprland/general.nix).
      env = [
        { _args = [ "GTK_USE_PORTAL" "1" ]; }
        { _args = [ "GDK_DEBUG" "portals" ]; }
      ];

      # Fullscreen on whichever screen it opens on: the layout fits itself
      # to the window (side panels, then shortcuts, then the preview give
      # way on small screens), so a 1920x1080 monitor and the scaled laptop
      # screen both get every panel.
      window_rule = [
        { match.class = "^(matrix\\.path-picker)$"; fullscreen = true; }
      ];
    };

    # Qt 6 apps keep the qt6ct theme but hand file dialogs to the portal.
    # Qt 5 apps are not covered (qt5ct is not installed) and keep their own.
    # This file is read-only, so the qt6ct settings window cannot save over it.
    xdg.configFile."qt6ct/qt6ct.conf".text = ''
      [Appearance]
      standard_dialogs=xdgdesktopportal
    '';
  };
}
