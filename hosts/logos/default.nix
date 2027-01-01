# hosts/logos/default.nix — logos, the phone: a POCO X3 NFC on crDroid (Android 16, based on LineageOS), configured
# by Nixup (github:by-architect/nixup, once called Seraph), which makes an Android phone match a configuration.nix the way NixOS does.
# Its apps, their settings, the phone's own settings and its services, as the phone has them.
#
# How it works:
#   1. Not a NixOS machine: matrix.machine.system = "android" below, so the flake makes it
#      nixupConfigurations.logos (with Nixup's lib.nixupSystem) instead of a nixosConfiguration.
#   2. The computer building the phone reads the vault for the host name and user
#      (its vault note host-logos), the Tailscale key, the backups' password, the SSH keys and host key (ssh-main in
#      the vault), the primary Nextcloud login for calendars and contacts, and the
#      computers adb trusts (adbKey in each machine's vault note). A secret reaches the phone as a file only
#      root can read, separate from the profile.
#   3. nixup-rebuild sends the result to the phone and applies it there, through `ssh logos` (its own sshd, as
#      the phone's login user, then su) or adb:
#        matrix build logos                              (pulls main in ~/Matrix and builds there)
#        nix run '.#nixup-rebuild' -- switch --flake '.#logos' --target-host logos
#      dry-activate instead of switch shows what would change, and changes nothing.
#   4. The phone keeps every option's meaning from Nixup: null is not managed (the phone keeps what was set by
#      hand), and an option taken out again goes back to how it was. Every option: Nixup's config/template.nix.
#   5. Home Manager works as on the PCs: the flake imports its NixOS module, and Nixup runs each user's activation on
#      the phone (it links the files into the home, at each build and at the phone's start). The login user's own
#      modules go in section 5's home-manager.users, as a PC's go in its home-manager.users.
#
#   1. Apps, packages and repositories
#   2. App settings
#   3. System settings
#   4. Backups
#   5. Scripts and services
{ config, lib, pkgs, inputs, hostName, ... }@args:
let
  # The phone’s vault note holds its machine settings.
  me = vault."host-logos";   # this machine's data: its vault note (setup-vault-hosts.sh makes it)
  hostData = import ../../matrix/helpers/host-data.nix { };   # every machine's data, from their vault notes
  net = (import ../../matrix/helpers/network-helper.nix { }).forHost "logos";   # every machine's address, and what may reach what

  # The apps Seraph backs up as android.backup.defaults says (section 4): every app installed from a repository
  # (android.packages, whatever module put it there). The apps from elsewhere are backed up as their own modules say.
  appId = app: if builtins.isString app then app else app._id or app.id;
  fromRepositories = lib.concatMap (map appId) (lib.attrValues config.android.packages);
  vault = import ../../matrix/helpers/vault.nix { };   # the vault: vault.<item>.<field> (matrix vault list)
  private = import ../../matrix/helpers/private-settings.nix { inherit vault; };
  cardRoot = args.matrixPaths.cardRoot or private.cardRoot;
in
{
  # ==== 1. Apps, packages and repositories =====================================================
  # Every app is a module of its own, with its package, its repository and its settings (modules/android/apps/<app>):
  # importing it is all a phone does.
  imports = [
    ../../matrix/system/machine.nix                # what kind of machine this is (matrix.machine below)

    # SSH, as on every machine: the port in secrets, keys only, no root, only the machines that may reach it (their
    # matrix.machine.access: your machines, not a test phone), their
    # keys and their host key. Who the phone is comes from networking.hostName below (its vault note host-logos).
    ../../matrix/system/ssh.nix

    # Tailscale and Syncthing, the same modules as every machine's: the login key from the vault, the
    # Syncthing devices, cert and key from the vault, its folders in matrix.machine.syncthing (section 3).
    # What only the phone has is in section 5.
    ../../matrix/system/tailscale.nix
    ../../matrix/home/syncthing     # folders: matrix.machine.syncthing (section 3)

    # Every app reaches the tailnet's machines by their 100.x addresses, through Tailscale (no VPN slot).
    ../../modules/android/services/tailnet-routes

    # Every wrong PIN, password or pattern on the lock screen, and every unknown fingerprint, in
    # `matrix log password` like the PCs' wrong passwords; a wrong PIN notifies in the "Matrix" room.
    ../../modules/android/services/password-watch


    # Each start of the phone, in `matrix log boot` like the PCs' starts; it notifies at once.
    ../../modules/android/services/boot-watch
    ../../modules/android/services/daily-reboot

    # Its texts in Matrix, one room per conversation, and what is written there sent as texts: the SMS bridge on
    # mjolnir (modules/server/synapse/sms.nix). The phone's own SMS app sends them (settings in section 5).
    ../../modules/android/services/sms-bridge

    # From F-Droid (modules/android/repos/fdroid.nix)
    ../../modules/android/apps/jtx-board
    ../../modules/android/apps/aurora-store
    ../../modules/android/apps/acode
    ../../modules/android/apps/frequent-habits
    # ../../modules/android/apps/neo-backup
    ../../modules/android/apps/neo-store
    ../../modules/android/apps/nextcloud
    ../../modules/android/apps/ma-contacts
    # ../../modules/android/apps/zorinconnect
    ../../modules/android/apps/disky
    ../../modules/android/apps/calendula
    ../../modules/android/apps/kvaesitso
    ../../modules/android/apps/omalauncher
    ../../modules/android/apps/aves-libre
    ../../modules/android/apps/chatlaunch
    ../../modules/android/apps/etchdroid
    ../../modules/android/apps/element-classic
    ../../modules/android/apps/element-x
    # ../../modules/android/apps/geminiassist
    ../../modules/android/apps/app-manager
    # ../../modules/android/apps/ntfy               # replaced by Nixup's own services.ntfy, UnifiedPush too (section 5)
    ../../modules/android/apps/thunderbird
    ../../modules/android/apps/adaway
    ../../modules/android/apps/breezy-weather
    ../../modules/android/apps/f-droid
    ../../modules/android/apps/vernet
    # ../../modules/android/apps/fennec
    ../../modules/android/apps/libretorrent
    ../../modules/android/apps/newpipe
    ../../modules/android/apps/vlc
    ../../modules/android/apps/image-toolbox
    ../../modules/android/apps/metiq
    # Once from Google Play, whose copies F-Droid's builds cannot update: each is backed up and uninstalled before
    # the build that installs it from F-Droid (see each module)
    ../../modules/android/apps/localsend
    # ../../modules/android/apps/proton-vpn   # Proton VPN: not used any more (OpenVPN when a VPN is needed)

    # From IzzyOnDroid
    ../../modules/android/repos/izzyondroid.nix
    ../../modules/android/apps/audire
    ../../modules/android/apps/amaze
    ../../modules/android/apps/magisk
    # ../../modules/android/apps/snapcast
    ../../modules/android/apps/izzyondroid
    # ../../modules/android/apps/shizuku
    # ../../modules/android/apps/wizestream

    # From the Guardian Project
    ../../modules/android/apps/signal
    # ../../modules/android/apps/tor-browser

    # From ByArchitect
    ../../modules/android/apps/dejavu
    ../../modules/android/apps/operator
    ../../modules/android/apps/dicio              # custom voice client for mjolnir

    # From their developers' releases (GitHub), signed with the keys of the copies the phone had
    ../../modules/android/apps/obtainium
    ../../modules/android/apps/proton-mail
    ../../modules/android/apps/bitwarden
    # Once from Google Play, signed with another key: backed up and uninstalled before the build that installs it
    # ../../modules/android/apps/omni-browser
    # ../../modules/android/apps/candy-browser
    # ../../modules/android/apps/clint-browser
    # ../../modules/android/apps/sideraven

    # Apps that came with the phone: their settings only
    ../../modules/android/apps/dialer
    ../../modules/android/apps/messaging
    ../../modules/android/apps/contacts
    ../../modules/android/apps/etar
    # ../../modules/android/apps/game-space

    # From Google Play (modules/android/repos/playstore.nix), installed and kept up to date, with the Google account
    # and token in the vault (googlePlay): no sign-in on the phone
    # ../../modules/android/apps/telegram
    # ../../modules/android/apps/addy-io             # F-Droid has it too, with another key (see its module)
    ../../modules/android/apps/obsidian            # its GitHub releases have it too, with another key
    ../../modules/android/apps/whatsapp
    ../../modules/android/apps/moovit
    ../../modules/android/apps/canva
    ../../modules/android/apps/abb-akilli-kent
    # ../../modules/android/apps/letgo
    ../../modules/android/apps/aftership
    # ../../modules/android/apps/chrome
    ../../modules/android/apps/claude
    ../../modules/android/apps/chess-com
    # ../../modules/android/apps/bundle
    ../../modules/android/apps/getir
    ../../modules/android/apps/github
    ../../modules/android/apps/google-translate
    # ../../modules/android/apps/gboard
    # ../../modules/android/apps/ezan-vakti
    ../../modules/android/apps/altos-adventure
    ../../modules/android/apps/obilet
    ../../modules/android/apps/onlyoffice
    ../../modules/android/apps/hepsiburada
    ../../modules/android/apps/stremio
    ../../modules/android/apps/espressolab
    # ../../modules/android/apps/halkbank
    ../../modules/android/apps/turk-telekom
    # ../../modules/android/apps/vivaldi
    # ../../modules/android/apps/magic-tiles
    ../../modules/android/apps/device-info
    ../../modules/android/apps/deezer
    # ../../modules/android/apps/home-workout
    ../../modules/android/apps/kentkart
    # ../../modules/android/apps/firefox
    ../../modules/android/apps/firefox-focus
    ../../modules/android/apps/yandex-maps
    # ../../modules/android/apps/yandex-navigator
    ../../modules/android/apps/e-nabiz
    ../../modules/android/apps/mhrs
    ../../modules/android/apps/mafa
    ../../modules/android/apps/e-devlet

    # Own builds and apps installed by hand: their settings and backups
    ../../modules/android/apps/haber-kupu
    ../../modules/android/apps/hadith
    ../../modules/android/apps/vantage
    ../../modules/android/apps/ecommerce-demo
    # ../../modules/android/apps/unity-urp-template
    # ../../modules/android/apps/kvaesitso-debug
    # ../../modules/android/apps/pojavlauncher-debug
    # ../../modules/android/apps/emergency-call
    # ../../modules/android/apps/seraph-manager
    ../../modules/android/apps/kotatsu

    # Services the phone runs itself, from Nix packages (modules/android/services/<name>)
    ../../modules/android/services/mpd             # MPD, in place of the MPD app (settings in section 5)
  ];

  # Keep Kvaesitso installed as a fallback while Omalauncher handles Home.
  android.apps."de.mm20.launcher2.release".defaultFor = lib.mkForce [ ];

  # ── Secrets, from the vault ─────────────────────────────────────────────
  # Every secret this phone's modules take, set straight from the vault: nx-vault fetches it before every
  # build, on the machine that builds this phone. (The app backups' password and the calendars' login are read
  # where they are used, below.)
  programs.tailscale.authKey = vault."key-tailscale".key;
  # The main SSH key pair: the phone's host key, as every main machine's.
  services.ssh.privateKey = vault."ssh-main".key;
  services.ssh.publicKey = vault."ssh-main".pub;
  # Syncthing: this phone's identity, and the devices it pairs with, by their id.
  services.syncthing.deviceKey = vault."service-syncthing-logos".key;
  services.syncthing.deviceCert = vault."service-syncthing-logos".cert;
  services.syncthing.deviceIds = {
    logos = vault."service-syncthing-logos".id;
    # The machines it shares folders with (their matrix.machine.syncthing): without their ids it cannot name them.
    mjolnir = vault."service-syncthing-mjolnir".id;
    nebuchadnezzar = vault."service-syncthing-nebuchadnezzar".id;
  };
  services.sms-bridge.appserviceToken = vault."server-synapse-bridge-sms_kdeconnect".key;   # the SMS bridge
  # Google Play's apps: the account Aurora Store downloads with, and its token (a secret file on the phone).
  android.playstore = {
    account = private.play.user;
    tokenFile = private.play.playToken;
  };


    android.strict = {
    enable = true;                               # true: remove the apps no list has
    keep = [ ];                                   # apps to keep all the same, like "com.example.bank"
  };

  # Every app the phone has is in the list above (but the old MPD app, which the MPD service replaces: both want port
  # 6600). Every app comes from somewhere a build installs and updates it from: a repository, its developer's
  # releases or Google Play. Only the apps that came with the phone, own builds and apps installed by hand stay as they
  # are: Nixup installs nothing for them. An app that moves to a source signed with another key (F-Droid's builds of a
  # Google Play app) is backed up and uninstalled first: a build stops while the phone has the other copy, and the
  # build after installs it and brings its data back from the backup.

  # ==== 2. App settings ========================================================================
  # Stage the launcher sources in Nixup without selecting a layout.
  programs.omalauncher.files = import ./omalauncher.nix;

  # ==== 3. System settings =====================================================================
  # Android's own settings; a phone without what one needs is told while building, and skipped.

  # With NixOS's names, so a module shared with a NixOS machine sets them on both.
  networking.hostName = "logos";                 # phone name: device name, tailnet name; picks its vault note host-logos

  # What kind of machine this is (matrix/system/machine.nix), in plain values: the flake and the
  # other machines read it straight from this file.
  matrix.machine = {
    system = "android";
    architecture = "aarch64";
    access = "all";   # the machines it may reach: every one
    batteryExist = true;
    consumableNetwork = true;
    sync = {
      continueOnMobileData = true;
      pauseOnDataSaver = true;                   # Data Saver is all that holds sync back: mobile data alone does not
      continueOnBattery = true;
      minBatteryPercent = 20;
    };
  };
  # Its Syncthing folders, by id (matrix/home/syncthing), plain values too: the other machines read them from this
  # file. A folder syncs between every machine that lists the same id, each at its own path, and each leaves out
  # what its own ignore says. Seraph makes each folder and sends its ignore patterns.
  matrix.machine.syncthing = {
    # The Obsidian vault, as on the PCs. Each device keeps its own open notes and pane layout (workspace files),
    # so they never make conflict copies.
    obsidian = { path = "${cardRoot}/Documents/Obsidian"; ignore = [ "/.obsidian/workspace*.json" ]; };
    # The music library MPD plays, the same as mjolnir's (on its local-storage drive), both ways. .sm-incoming:
    # unfinished copies of the old music mirror.
    music = { path = "${cardRoot}/Music"; ignore = [ "/Artists/.sm-incoming" ]; };
  };
  time.timeZone = null;                           # like "Europe/Istanbul"; null: from the network
  i18n.defaultLocale = "en_US.UTF-8";             # language ("en-US")
  # The same settings with Android's names (one set here wins over the one above):
  # android.settings.deviceName = "Logos";              # any text, like "Neo's phone"
  # android.settings.language = [ "en-US" "tr-TR" ];     # several languages, in order
  # android.settings.time.timeZone = "Europe/Istanbul";  # turns automaticTimeZone off

  android.settings.display = {
    darkMode = true;                              # dark theme
    fontScale = 1.15;                             # font size: 1.0 normal
    boldText = true;                              # bold text everywhere
    density = 320;                                # display size in dpi: smaller fits more (this phone's own: 400)
    screenTimeout = 30;                           # seconds until the screen goes off
    autoRotate = false;                           # turn with the phone
    autoBrightness = true;                        # brightness from the light around
    peakRefreshRate = null;                       # highest Hz (unset: the screen's highest)
    minRefreshRate = 120;                         # lowest Hz: 120 always smooth
    colorMode = "natural";                        # "natural", "boosted", "saturated", "adaptive"
    alwaysOn = null;                              # always-on display (this phone has none)
    wakeForNotifications = false;                 # screen on for new notifications
    doubleTapToWake = false;                      # double-tap the screen to wake
    liftToWake = null;                            # wake when picked up (no sensor on this phone)
    nightLight = {                                # warmer screen at night
      schedule = null;                            # "none", "sunsetToSunrise", "custom" (now by hand)
      from = null;                                # "22:00", with schedule = "custom"
      to = null;                                  # "06:30"
      temperature = null;                         # kelvin: lower is warmer
    };
    screenSaver = {
      enable = false;                             # clock or photos instead of a dark screen
      whileCharging = true;
      whileDocked = false;
    };
  };

  android.settings.navigation.mode = "gestures";  # "gestures", "threeButton", "twoButton"

  android.settings.sound = {
    touchSounds = false;                          # tap sounds
    touchVibration = true;                        # vibrate on taps
    dialpadTones = true;
    screenLockSound = true;                       # sound on lock and unlock
    chargingSound = true;
    chargingVibration = true;
    vibrateForCalls = true;
    rampingRinger = false;                        # vibrate first, then ring louder
    keyboardVibration = true;
  };

  android.settings.time = {
    automatic = true;                             # time from the network
    automaticTimeZone = true;                     # time zone from the network
    format24h = true;                             # 24-hour clock
  };

  android.settings.keyboard = {
    default = "com.android.inputmethod.latin/.LatinIME";   # keyboard in use (`ime list -a -s` lists them)
    showWithPhysicalKeyboard = false;             # on-screen keyboard with a real one
    spellChecker = null;
  };

  android.settings.network = {
    privateDns = null;                            # "off", "automatic", or a host like "dns.quad9.net"
    dataSaver = null;                             # leave the switch to Android; sync follows its live value
    wifiScanning = false;                         # Wi-Fi scans for location, even when off
    bluetoothScanning = null;                     # same for Bluetooth
    captivePortalCheck = null;                    # look for sign-in pages (asks a server)
    openWifiNotification = true;                  # tell about open networks
    wifiWakeup = true;                            # Wi-Fi on near saved networks
  };

  android.settings.location = {
    enable = false;                               # location on or off
    assistedGps = true;                           # faster GPS with network help
  };

  android.settings.lockScreen = {
    notifications = false;                        # notifications on the lock screen
    sensitiveNotifications = true;                # what they say, too
    silentNotifications = false;
    lockAfter = null;                             # seconds after the screen goes off
    wallet = true;
    deviceControls = false;                       # smart home controls
    qrCodeScanner = false;
  };

  android.settings.notifications = {
    dots = true;                                  # dots on app icons
    bubbles = true;                               # floating chat bubbles
    snooze = null;
    history = true;                               # keep a history
    popUp = false;                                # pop up on the screen (heads-up)
    light = false;                                # notification light
    flash.camera = false;                         # flash the camera light
    flash.screen = false;                         # flash the screen
    mediaResume = null;                           # keep the media player after the app closes
    mediaOnLockScreen = null;                     # media player on the lock screen
  };

  android.settings.gestures = {
    oneHandedMode = false;                        # bring the top of the screen down
    swipeDownForNotifications = false;            # swipe down at the bottom for notifications
    holdPower = "assistant";                      # "assistant" or "powerMenu"
    powerAndVolumeUp = "powerMenu";               # "nothing", "mute", "powerMenu"
    preventRinging = "vibrate";                   # "off", "vibrate", "mute"
  };

  android.settings.power = {
    batterySaverAt = null;                        # battery saver at this percent (0: never)
    adaptiveBattery = null;                       # limit apps not used often
  };

  android.settings.developer = {
    enable = true;                                # Developer options shown
    usbDebugging = true;                          # adb (false cuts it, also for seraph-rebuild)
    stayAwake = false;                            # screen on while charging
    animationScale = 1;                           # 0.5: twice as fast, 0: off
    showTaps = false;
    pointerLocation = null;                       # touch position over the screen
    windowBlurs = false;                          # blur behind panels
    mobileDataAlwaysOn = true;                    # mobile data ready while on Wi-Fi
    verifyAdbApps = false;                        # check apps installed over adb
    freeformWindows = null;                       # floating windows
    forceResizable = null;                        # every app resizable
  };

  android.settings.accessibility = {
    colorInversion = null;
    highContrastText = false;
    colorCorrection = null;                       # "off", "deuteranomaly", "protanomaly", "tritanomaly", "grayscale"
    magnification = false;                        # triple-tap to zoom
    touchAndHoldDelay = 400;                      # long press in ms: 400 short, 1000 medium, 1500 long
    monoAudio = null;
    audioBalance = null;                          # -1 left, 0 middle, 1 right
  };

  android.settings.privacy.showPasswords = null;  # show a password's last letter while typing

  android.settings.autofill.service = "com.x8bit.bitwarden/com.x8bit.bitwarden.Autofill.AutofillService";   # Bitwarden fills passwords

  android.settings.quickSettings.tiles = [        # Quick Settings tiles, in order
    "internet"
    "bt"
    "hotspot"
    "location"
    "airplane"
    "caffeine"
    "rotation"
    "usb_tether"
    "flashlight"
    "cast"
    "screenrecord"
    "custom(org.lineageos.settings/.display.CabcTileService)"
    "battery"
    "saver"
    "dnd"
    "dark"
    "night"
    "mictoggle"
    "cameratoggle"
    "custom(org.lineageos.settings/.fpsinfo.FPSTileService)"
    "vpn"
    "custom(dev.theolm.wwc/.quicktile.ChatTile)"  # an app's own tile
  ];

  android.settings.statusBar.hiddenIcons = [ "rotate" ];   # status bar icons hidden

  # Any other setting of Android's tables, by its own name (as `settings put` takes it).
  android.settings.raw = {
    system = { };                                 # like { screen_off_timeout = 60000; }
    secure = { };
    global = { };
    lineage = {                                   # LineageOS's own tables
      system = { };
      secure = { };
      global = { };
    };
  };

  # LineageOS's own settings (on ROMs based on it, like crDroid).
  android.settings.lineage.statusBar = {
    clockPosition = "left";                       # "right", "center", "left"
    clockAutoHide = false;                        # hide the clock on the home screen
    amPm = "hidden";                              # "normal", "small", "hidden"
    batteryStyle = "icon";                        # "icon", "circle", "dottedCircle", "text"
    batteryPercent = "inside";                    # "hidden", "inside", "nextTo"
    doubleTapToSleep = true;                      # double-tap the status bar: screen off
  };

  android.settings.lineage.quickSettings = {
    quickPulldown = "off";                        # one-swipe Quick Settings at an edge: "off", "right", "left"
    autoBrightnessButton = true;                  # auto-brightness button by the slider
  };

  android.settings.lineage.buttons = {
    volumeWake = false;                           # volume buttons wake the phone
    volumeAnswerCall = false;                     # volume buttons answer calls
    volumeMusicControls = true;                   # hold volume: next or last track
    swapVolumeOnRotation = false;                 # volume up stays up when turned
    torchLongPressPower = false;                  # hold power: flashlight
    torchTimeout = null;                          # flashlight off after seconds (0: never)
    partialScreenshot = true;                     # power + volume down press: part of the screen
  };

  android.settings.lineage.sound = {
    increasingRing = false;                       # ringtone starts quiet
    volumePanelOnLeft = true;                     # volume panel on the left
  };

  android.settings.lineage.navigation.gestureHint = true;   # the gesture bar at the bottom

  android.settings.lineage.display = {
    proximityOnWake = null;                       # no waking in a pocket (no sensor on this phone)
    pureBlackDarkTheme = false;                   # black instead of dark grey
  };

  android.settings.lineage.lockScreen = {
    rotation = false;                             # lock screen turns with the phone
    scramblePin = null;                           # PIN digits in a new order each time
    mediaVisualizer = false;                      # music visualizer
  };

  android.settings.lineage.powerMenu = {
    actions = [ "emergency" "lockdown" "power" "restart" "screenshot" "bugreport" "logout" ];   # power menu buttons
    advancedRestart = true;                       # restart into recovery or bootloader
  };

  android.settings.lineage.chargingControl = {
    enable = false;                               # charge less, or later, to spare the battery
    mode = "auto";                                # "auto" (full by the alarm), "custom", "limit"
    limit = 80;                                   # stop at percent, with mode = "limit"
    start = "22:00";                              # with mode = "custom": from
    target = "06:00";                             # full by
  };

  android.settings.lineage.wakeOnPlug = false;     # screen on when the charger goes in or out
  android.settings.lineage.statsCollection = false;   # anonymous statistics to LineageOS

  # ==== 4. Backups =============================================================================
  # The apps' data, the accounts they add to Android (with their passwords and sync settings)
  # and permissions, and the APKs of the apps no repository has, backed up by the phone itself into a restic
  # repository (encrypted, each file stored once) on the SD card. An app is backed up after it was used (and at least
  # once a day). A build that installs an app from its repository, at its newest version, brings its data back from
  # the app's newest backup; an app that is on no list (an own build, one installed by hand) and not on the phone is
  # installed from its backed-up APK, with its data. Only an app without data of its own gets it back: a build never
  # writes over what it has.
  # What each app's backup takes: an app from a repository (Google Play too) its data (the defaults below: the
  # repository has its APK); an app from elsewhere what its own module says, its APK as a rule, and its data where
  # that is of any use.
  # By hand, as root (su -c nixup-backup): list, status, now, restore <app>, restic ...
  # The repository is a folder of its own in the SD card's Backup folder, which mjolnir copies every day
  # (logos-sd-backup-to-mjolnir in mjolnir's host file); Neo Backup (section 1) keeps its own there too.
  # An app's module can leave it out with android.apps."<app>".backup = false (Signal does: its keys stay in the
  # phone's keystore, so its data is of no use after a reinstall). A module that sets an app's backup needs a phone
  # with android.backup.repository: Nixup will not back an app up into nothing.
  android.backup = {
    repository = "${private.cardRoot}/Backup/Seraph";   # the SD card's Backup folder; made at the first backup
    # Nixup reads passwordFile while defining android.secrets. Check the path after both are defined.
    passwordFile = "/data/adb/nixup/secrets/backup-password";
    environmentFile = null;                       # a remote repository's keys (NAME=value): none for a folder
    initialize = true;                            # make the repository at the first backup
    apps = lib.unique fromRepositories;           # every app from a repository (see the top); the others: their modules
    folders = [ ];                                # [ "/storage/emulated/0/Documents" ]: the folders go to the PCs instead
    defaults = {                                  # what each app's backup takes, unless its module says otherwise
      apk = true;                                # not its APK: a build installs it from its repository, never from here
      data = true;                                # false: the APK alone
      include = [ "data" "deviceData" "storage" "accounts" ];   # also "media", "obb"; "accounts": the ones it adds to Android
      when = "auto";                              # "auto": after use; "schedule"; "manual"
      autoRestore = true;                         # data back when a build installs it; an app on no list from its APK
    };
    schedule = "daily";                           # "hourly", "weekly", "6h", ...: "auto" apps at least this often
    quietTime = "10m";                            # "auto": this long in the background first
    keep = {                                      # backups kept of each app (its APK and data) and folder; restic forget
      last = 3;                                   # the 3 newest
      hourly = 0;
      daily = 0;
      weekly = 0;
      monthly = 0;
      yearly = 0;
    };
    onlyWhileCharging = false;                    # by itself only on the charger (never on a low battery anyway)
  };

  # Nixup keeps the password in a root-only file off the backup card.
  android.secrets."backup-password".text = vault."service-backup-logos".key;   # from the vault
  assertions = [{
    assertion = config.android.backup.passwordFile == config.android.secrets."backup-password".path;
    message = "The backup password file must match Nixup's path for the backup-password secret.";
  }];

  # ==== 5. Scripts and services ================================================================
  # Services with NixOS's names and options, run by root from Nix packages, which the phone fetches
  # from cache.nixos.org (nixos-unstable) and runs where /nix exists. Logs: /data/adb/seraph/units.

  # Tailscale and Syncthing are the machines' modules (imported in section 1), with Seraph's meaning of each option
  # (Seraph's config/template.nix lists them); only what this phone alone has is here.
  # Userspace mode gives the phone's apps no route to the tailnet: tailnet-routes (imported above) gives every app
  # one, through a SOCKS5 proxy on 127.0.0.1:1055 it adds. This one is an HTTP proxy for apps that take one.
  services.tailscale.extraDaemonFlags = [ "--outbound-http-proxy-listen=127.0.0.1:1056" ];
  # Syncthing runs as root, its GUI on a socket only root reaches. A folder reaches the phone like any machine's:
  # its id and its path here ("/storage/emulated/0/<folder>") in matrix.machine.syncthing (section 3).
  # It answers on the tailnet only (127.0.0.1, where Tailscale passes the tailnet on). Syncthing, rsync pairs
  # and the laptop on this phone's hotspot all follow the Data Saver and size rules in matrix.machine.sync.

  # adb, Android's debugging bridge: on, over the network too (from each boot on), and the computers it lets in
  # without asking "Allow USB debugging?": every machine that may reach this one (matrix.machine.access in their host files:
  # never a test phone's) with an adbKey in its vault note (logos's own is Termux's adb). NixOS has nothing like
  # it, so it is Android's own: android.adb.
  android.adb = {
    enable = true;                                # adb on (USB debugging); null: not managed
    port = 5555;                                  # over the network too: adb connect <phone>:5555
    trustedKeys = lib.concatMap (machine: lib.optional (machine.adbKey != null) machine.adbKey)   # each one's ~/.android/adbkey.pub,
      (lib.attrValues net.reachedBy ++ [ net.self ]);                                           # and its own Termux's
    trustedKeyFiles = [ ];                        # the same from files: ./laptop-adbkey.pub, or a full path on the phone
    forgetUnused = false;                         # keep every computer (Android forgets one unused for 7 days)
  };

  # The login user (user in its vault note host-logos): Seraph's own Android user, so it needs no other app. Its
  # uid is the Seraph app's, looked up on the phone at each build; it may use su as Seraph may (seraph-rebuild's
  # `ssh logos`, then su). Its home is Seraph's /home/<user>, there from the phone's start on, before it is first
  # unlocked (Termux's home is not, so password-watch and boot-watch could not write there at boot). Its SSH keys come
  # from the ssh module; its shell is zsh, as on the PCs, with the zsh module's setup from Home Manager (section 5).
  # The app's terminal is root's shell (Nixup's login, bash), not this user's.
  users.users.${me.user} = {
    isNormalUser = true;
    androidApp = "dev.nixup.manager";             # the uid of Nixup's app
    description = me.fullName or "";              # the full name, from its vault note
    extraGroups = [ "inet" "everybody" "external_storage" ];   # network, and the shared storage
    shell = pkgs.zsh;                             # ssh sessions start zsh, not Nixup's login (bash)
  };
  # The user's shell must be enabled system-wide too: it writes /etc/zshenv, which gives zsh the PATH, time zone and
  # environment.extraInit Nixup's login gives bash.
  programs.zsh.enable = true;

  # ---- Home Manager --------------------------------------------------------------------------
  # As the PCs' host files set it; the flake imports Home Manager's NixOS module (mkPhone), and
  # Nixup runs it on the phone. What the phone has not got: a desktop session, a D-Bus session bus, systemd --user
  # (Nixup's engine runs the user's services instead). Packages cache.nixos.org has not got are built on the phone.
  home-manager = {
    useGlobalPkgs = true;                         # the phone's pkgs (one evaluation of nixpkgs, not two)
    useUserPackages = true;
    backupFileExtension = "backup";               # a file of the user's in the way is moved aside, not refused
    extraSpecialArgs = { inherit inputs hostName; };
    users.${me.user} = { config, ... }: {
      home.stateVersion = "26.05";                # the Home Manager release first used here. Never change it.
      imports = [
        # The login user's modules, from modules/home-manager, as a PC's home-manager.users imports them:
        ../../matrix/home/zsh
        ../../modules/home-manager/apps/git/default.nix
      ];
      programs.git.settings.user = private.gitUser;
      programs.git.allowedSigningKey = vault."ssh-main".pub;   # the main key pair's public half checks signed commits
      programs.zsh.machines = hostData;   # ssh-<machine> for the machines this one may reach
      # The server's SSH filesystem follows these links on the phone.
      # The assistant only sees these two storage roots through its file service.
      home.file."assistant-shared".source = config.lib.file.mkOutOfStoreSymlink "/storage/emulated/0";
      home.file."assistant-card".source = config.lib.file.mkOutOfStoreSymlink private.cardRoot;
    };
  };

  # Wrong PINs and fingerprints on the lock screen, and each start of the phone, written into the login
  # user's home (section 1's imports), where the PCs read them over SSH.
  services.password-watch.user = me.user;
  services.boot-watch.user = me.user;

  # The phone's local time. Android may keep apps locked until the first unlock.
  services.daily-reboot = {
    enable = true;
    time = "03:00";
  };

  # The SMS bridge on mjolnir (synapse.bridges.sms.port there), over the tailnet.
  services.sms-bridge.server = "http://${net.hosts.mjolnir.ip}:8090";

  # MPD, the music player the PCs control (rmpc, mpd-mpris) over the tailnet, port 6600: the library is the copy
  # Syncthing keeps on the SD card, Artists/ and playlists/, the same as mjolnir's library (on its local-storage
  # drive). Its sound comes out of the phone itself (Termux's MPD, which has Android's sound output); `matrix
  # voice` plays it on another machine instead, or another machine's sound here. Every setting:
  # modules/android/services/mpd.
  services.mpd = {
    musicDirectory = "${private.cardRoot}/Music";  # the SD card's Music folder
    playlistDirectory = "${private.cardRoot}/Music/playlists";   # synced with mjolnir's playlists
    autoUpdate = true;                            # find new songs itself: Syncthing does not tell it (the mirror did)
    output.type = "phone";                        # "phone" (its speakers), "snapcast" (the Snapcast app), "httpd", "none"
  };

  # Calendars, contacts and tasks from mjolnir's Nextcloud, the same ones the PCs' calendar sync (vdirsyncer-sync) and
  # the assistant use: Nixup's own CalDAV/CardDAV sync (Nixup 0.1.9, DAVx5's sync code inside Nixup's app), with no
  # DAVx5 app. The build adds the account with no taps, checks the login first and waits for the first sync. Its
  # calendars (Reminders, Personal, …) are in the phone's Calendar, its address books in Contacts (each one an
  # account of its own, "Nixup address book"), its task lists in jtx Board. Each change made on the phone is synced
  # at once; what changed on Nextcloud comes every syncInterval. The login is the primary Nextcloud account in the vault;
  # its password reaches the phone as a root-only secret, never the profile. Android's Settings → Accounts →
  # Nextcloud → Sync now syncs it by hand. DAVx5, which did this before, is on no list now: strict mode hides it.
  services.caldav = {
    enable = true;
    syncCollections = "all";                      # every calendar, address book and task list, and new ones as they come
    syncInterval = 30;                            # minutes; the PCs sync every 15, the phone a little less for its battery
    wifiOnly = false;                             # mjolnir is on the tailnet, over mobile data too
    pastDays = 90;                                # events older than 90 days stay on Nextcloud only
    defaultAlarm = null;                          # the events' own reminders, none added
    manageCalendarColors = true;                  # the calendars' colors are Nextcloud's
    eventColors = false;
    contactGroupMethod = "groupVCards";           # Nextcloud keeps each contact group as a vCard of its own
    tasksApp = "at.techbee.jtx";                  # the task lists go to jtx Board (modules/android/apps/jtx-board)
    accounts.nextcloud = {
      url = "http://${net.hosts.mjolnir.dns}:8001/remote.php/dav";   # mjolnir's Nextcloud (services.nextcloud.port there)
      userName = private.primary.user;
      passwordFile = pkgs.writeText "caldav-nextcloud-password" private.primary.password;
      accountName = "Nextcloud";                  # its name in Android's accounts and under the phone's calendars
      collections = null;                         # as syncCollections says
      exclude = [ ];
    };
  };

  # mjolnir's ntfy, with no ntfy app: Nixup's own ntfy service does both of the app's jobs (its Services tab has the
  # service and its log).
  #   1. The phone's topic there, "logos": each message is a notification of Nixup's app. Any machine or script on the
  #      tailnet sends one:
  #        curl -H "Title: Backup" -H "Priority: high" -H "Tags: warning" -d "The backup drive is full" \
  #          https://mjolnir.<tailnet>.ts.net:8443/logos
  #   2. UnifiedPush: Nixup's app is the push distributor Element and Element X pick in their notification settings
  #      (once, after the build that removes the ntfy app). Each gets a private topic on mjolnir (up…), which it gives
  #      Synapse, and each push on it goes to that app, which shows its own notification.
  # A message sent while the phone was away comes once it is back (mjolnir keeps them 12 hours). mjolnir answers only
  # over the tailnet, so no topic needs a login.
  services.ntfy = {
    enable = true;
    server = "https://${net.hosts.mjolnir.dns}:8443";   # mjolnir's ntfy over HTTPS (services.ntfy.tailscaleServePort there)
    topics = [ config.networking.hostName ];      # "logos"; more: "name", or { topic = "backups"; name = "Backups"; }
    unifiedPush.enable = true;                    # Nixup is the phone's UnifiedPush distributor, in place of the ntfy app
    unifiedPush.server = null;                    # the apps' topics on server above (mjolnir, ntfy's Matrix gateway there)
  };

  # Nix packages for the shells (the app's terminal, ssh sessions, su -c seraph-shell): rsync for the PCs' sync pairs,
  # which copy over SSH with the phone's own rsync.
  environment.systemPackages = with pkgs; [ rsync ];

  nixpkgs.config = { };                           # nixpkgs settings, like { allowUnfree = true; }
  nixpkgs.overlays = [ ];                         # changed packages (only what cache.nixos.org has)
  nixpkgs.hostPlatform = "aarch64-linux";         # the phone's processor: 64-bit ARM

  system.activationScripts = { };                 # scripts at each build: not on the phone yet
}
