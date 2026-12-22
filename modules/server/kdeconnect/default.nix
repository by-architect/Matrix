# kdeconnect — a KDE Connect link to the phones, on a server with no screen.
#
# How it works:
#   1. Runs kdeconnectd with what a desktop would give it: a private D-Bus bus
#      on a fixed socket, an offscreen Qt screen, and its own config folder.
#   2. Its identity (certificate, key, paired phones) comes from the vault,
#      so a rebuild or a new machine stays paired with the phone.
#   3. Phones in `customDevices` are called directly (a tailnet has no
#      broadcast): the host file lists them.
#   4. A small loop checks every `reconnectSeconds` that each of them is
#      still linked, and calls them again at once when one is not.
#   5. autoPair (on by default): every Android phone and tablet on the
#      tailnet that asks to pair is accepted at once, and one in reach that
#      is not paired is asked (tap Accept on it). It may only text through
#      this machine (autoPair.plugins). pair-script.nix.
#   6. Adds the `kdeconnect-sms` command (sms-script.nix).
#
# Use it:      import it in a host: imports = [ …/modules/server/kdeconnect ];
# Settings:    identity, in the host file from the vault, and customDevices, in the host file.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.kdeconnect;

  # The bus both the daemon and any client speak on. A fixed path rather than
  # `dbus-run-session`, which invents a random address that only its own child
  # can see — no use when the bridge is a separate process that has to reach
  # the same daemon.
  busSocket = "/run/matrix-server-kdeconnect/bus";
  busAddress = "unix:path=${busSocket}";

  # customDevices is what makes this work over Tailscale at all. KDE Connect
  # finds devices by UDP broadcast to the local subnet, and a tailnet carries
  # no broadcast traffic, so the phone would never be discovered no matter how
  # reachable it is. Listing its address makes the daemon probe it directly.
  seedConfig = pkgs.writeShellScript "kdeconnect-seed-config" ''
    set -eu
    conf="${cfg.dataPath}/config/kdeconnect/config"
    mkdir -p "$(dirname "$conf")"
    touch "$conf"

    # Rewritten in place rather than declared: the daemon stores its generated
    # device id and name in this same file, so overwriting it would throw away
    # the identity — and with it the pairing — on every rebuild.
    ${pkgs.python3}/bin/python3 - "$conf" ${lib.escapeShellArgs cfg.customDevices} <<'PY'
    import configparser, sys

    path, devices = sys.argv[1], sys.argv[2:]
    parser = configparser.ConfigParser()
    parser.optionxform = str          # Qt keys are case-sensitive
    parser.read(path)

    # QSettings puts ungrouped keys in [General].
    if not parser.has_section("General"):
        parser.add_section("General")

    # Qt serialises a QStringList into an INI value comma-separated.
    wanted = ", ".join(devices)
    if parser.get("General", "customDevices", fallback=None) != wanted:
        parser.set("General", "customDevices", wanted)
        with open(path, "w") as fh:
            parser.write(fh, space_around_delimiters=False)
        print(f"set customDevices={wanted}")
    PY
  '';

  # A bus that cannot start anything by itself.
  #
  # The stock session config lists <servicedir>s, which makes the bus
  # *activate* a service the moment a client asks for a name nobody owns. That
  # is exactly wrong here: a client call would spawn a second kdeconnectd from
  # the package's .service file, outside this unit and therefore without
  # QT_QPA_PLATFORM, which then aborts trying to open an X display on a server
  # that has none. The visible failure is a Qt crash from what looks like a
  # Python script, which tells you nothing about the real problem.
  #
  # No <servicedir> means no activation: the only kdeconnectd that can exist
  # is the one started below, and asking for it when it is down gives a clean
  # "name has no owner" instead of a core dump.
  busConfig = pkgs.writeText "kdeconnect-bus.conf" ''
    <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
      "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
    <busconfig>
      <type>session</type>
      <listen>${busAddress}</listen>
      <policy context="default">
        <allow send_destination="*" eavesdrop="true"/>
        <allow eavesdrop="true"/>
        <allow own="*"/>
      </policy>
    </busconfig>
  '';

  # The daemon calls the phones only when it starts or the network changes,
  # and the phones do the same. A link that drops (phone asleep, switched
  # from Wi-Fi to mobile data) can stay down for a long time, and SMS wait
  # with it. forceOnNetworkChange makes the daemon call every customDevices
  # address again, which is what brings the link back. Checked per address,
  # so one phone being away does not hide that another is too.
  reconnectLoop = import ./reconnect-script.nix {
    inherit pkgs lib busAddress;
    addresses = cfg.customDevices;
    seconds = cfg.reconnectSeconds;
  };

  pairPython = pkgs.python3.withPackages (ps: [ ps.dbus-next ]);
  pairArgs = [
    "--state" "${cfg.dataPath}/auto-pair.json"
    "--request-every-hours" (toString cfg.autoPair.requestEveryHours)
    "--types" ] ++ cfg.autoPair.types
    ++ [ "--networks" ] ++ cfg.autoPair.networks
    ++ lib.optionals (cfg.autoPair.plugins != null) ([ "--plugins" ] ++ cfg.autoPair.plugins);

  identityFiles = lib.optionalAttrs (cfg.identity != null) {
    "certificate.pem" = pkgs.writeText "kdeconnect-certificate.pem"
      (lib.concatStringsSep "\n" cfg.identity.certificate + "\n");
    "privateKey.pem" = pkgs.writeText "kdeconnect-privateKey.pem"
      (lib.concatStringsSep "\n" cfg.identity.privateKey + "\n");
  };

  configFile = pkgs.writeText "kdeconnect-config"
    (lib.concatStringsSep "\n" (cfg.identity.config or [ ]) + "\n");

  trustedDevicesFile = pkgs.writeText "kdeconnect-trusted_devices"
    (lib.concatStringsSep "\n" (cfg.identity.trustedDevices or [ ]) + "\n");

  installIdentity = pkgs.writeShellScript "kdeconnect-install-identity" ''
    set -eu
    dir="${cfg.dataPath}/config/kdeconnect"
    mkdir -p "$dir"

    ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: file: ''
      install -m ${if name == "privateKey.pem" then "600" else "644"} \
        ${file} "$dir/${name}"
    '') identityFiles)}

    # config carries keyAlgorithm, which has to describe the key actually
    # installed above, and the device name. Merged rather than written so the
    # customDevices seeding that follows is not undone.
    ${pkgs.python3}/bin/python3 - "$dir/config" ${configFile} <<'PY'
    import configparser, sys

    target, declared = sys.argv[1], sys.argv[2]
    parsers = []
    for path in (target, declared):
        parser = configparser.ConfigParser()
        parser.optionxform = str
        parser.read(path)
        parsers.append(parser)
    current, wanted = parsers

    for section in wanted.sections():
        if not current.has_section(section):
            current.add_section(section)
        for key, value in wanted.items(section):
            current.set(section, key, value)

    with open(target, "w") as fh:
        current.write(fh, space_around_delimiters=False)
    PY

    # trusted_devices is merged, not installed. The daemon writes to this file
    # whenever a new device pairs, so replacing it wholesale would silently
    # undo any pairing made since the secrets snapshot — the exact failure
    # that is hardest to notice, because everything looks configured.
    ${pkgs.python3}/bin/python3 - "$dir/trusted_devices" ${trustedDevicesFile} <<'PY'
    import configparser, sys

    target, declared = sys.argv[1], sys.argv[2]

    def load(path):
        parser = configparser.ConfigParser()
        parser.optionxform = str
        parser.read(path)
        return parser

    current, wanted = load(target), load(declared)

    for section in wanted.sections():
        if not current.has_section(section):
            current.add_section(section)
        for key, value in wanted.items(section):
            current.set(section, key, value)

    extra = set(current.sections()) - set(wanted.sections())
    if extra:
        print(f"trusted devices not in secrets: {sorted(extra)} "
              f"— run `kdeconnect-sms export` to keep them across rebuilds")

    with open(target, "w") as fh:
        current.write(fh, space_around_delimiters=False)
    PY
  '';

  # dbus-daemon in the background, then the KDE Connect daemon in the
  # foreground so systemd tracks the process it actually cares about. Both die
  # together: systemd's default KillMode takes the whole cgroup down.
  runDaemon = pkgs.writeShellScript "kdeconnect-headless" ''
    set -eu
    ${pkgs.dbus}/bin/dbus-daemon --config-file=${busConfig} --fork \
      --print-address > /dev/null
    exec ${cfg.package}/bin/kdeconnectd
  '';

  # A wrapper so the tool can be run by hand without anyone having to know
  # where the bus socket is.
  smsTool = pkgs.writeShellScriptBin "kdeconnect-sms" ''
    export DBUS_SESSION_BUS_ADDRESS=${busAddress}
    # Nothing here is a Qt program, but if anything Qt ever does get spawned
    # from this side it must not try to open a display either.
    export QT_QPA_PLATFORM=offscreen
    # So `export` can read the identity files without being told where they are.
    export KDECONNECT_CONFIG_DIR=${cfg.dataPath}/config
    exec ${pkgs.python3.withPackages (ps: [ ps.dbus-next ])}/bin/python3 \
      ${import ./sms-script.nix { inherit pkgs; }} "$@"
  '';
in
{
  imports = [ ../common.nix ];   # the shared AppData/server folder
  options.services.kdeconnect = {
    user = lib.mkOption {
      type = lib.types.str;
      description = "The user KDE Connect runs as, who also owns its folders: the machine's main user.";
    };

    # Read-only, so that anything needing to reach this daemon says where the
    # bus is by referring to it rather than repeating the path and drifting.
    busAddress = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = busAddress;
      description = ''
        D-Bus address of this daemon's bus (for DBUS_SESSION_BUS_ADDRESS).
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.kdePackages.kdeconnect-kde;
      defaultText = lib.literalExpression "pkgs.kdePackages.kdeconnect-kde";
      description = "KDE Connect package providing kdeconnectd.";
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/kdeconnect";
      description = ''
        Folder for this daemon's config, data and cache.

        Kept apart from ~/.config/kdeconnect: the certificate and device id
        here are this machine's identity and must not clash with the desktop
        one that home-manager installs. Without `identity`, deleting it
        unpairs the phone.
      '';
    };

    identity = lib.mkOption {
      type = lib.types.nullOr (lib.types.attrsOf (lib.types.listOf lib.types.str));
      default = null;
      example = lib.literalExpression ''{ certificate = [ … ]; privateKey = [ … ]; config = [ … ]; trustedDevices = [ … ]; }'';
      description = ''
        This machine's KDE Connect identity and paired devices.

        Line lists: `certificate`, `privateKey`, `config`, `trustedDevices`.
        The phone knows a device by its certificate, so installing the same
        one keeps a rebuild, a reinstall or a new machine paired. Null makes
        the daemon create an identity on first start, kept only in `dataPath`.

        `trustedDevices` is merged into what the daemon has, so a newer
        pairing is kept. Run `kdeconnect-sms export` after pairing to copy it
        into the vault. Private: set it in the host file from the vault.
      '';
    };

    deviceName = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "Name shown for this machine in the phone's device list. Not used yet: the name comes from `identity`'s config.";
    };

    customDevices = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      example = [ "100.64.0.13" ];
      description = ''
        Addresses to contact directly instead of waiting to find them: the phones' tailnet addresses. Set it in the host file.

        Needed for any phone outside the local network. KDE Connect finds
        devices by UDP broadcast, and Tailscale carries no broadcast, so a
        phone on the tailnet stays invisible until it is listed here. A
        phone not listed can call this machine itself instead (KDE Connect
        app: Add devices by IP, this machine's tailnet address).
      '';
    };

    autoPair = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Pair with every allowed phone and tablet without a screen to accept on.

          A phone asking to pair is accepted at once when it is one of
          `types` and every address it is linked from is in `networks` (the
          tailnet, by default, which only your machines are on); anything else
          is left to time out, and said so in the log. A phone in reach that
          is not paired is asked to pair (tap Accept on it), at most every
          `requestEveryHours`. Off: pairing is by hand (`kdeconnect-sms pair`).
        '';
      };

      types = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "phone" "tablet" ];
        description = ''
          KDE Connect device types that are paired.

          KDE Connect on Android says "phone" or "tablet"; PCs say "desktop"
          or "laptop" and are never paired automatically.
        '';
      };

      networks = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "100.64.0.0/10" "fd7a:115c:a1e0::/48" ];
        example = [ "100.64.0.0/10" "192.168.1.0/24" ];
        description = ''
          Networks a phone must be linked from to be paired automatically.

          The tailnet's IPv4 and IPv6 ranges by default. Add a home network
          only if everyone on it may text through this machine.
        '';
      };

      requestEveryHours = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 24;
        description = ''
          How often to ask a phone in reach that is not paired, in hours.

          Asked once when it is first seen, then again after this long if it
          is still not paired (the request shows on the phone for 30 seconds).
          0 never asks: phones pair from their own side.
        '';
      };

      plugins = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = [ "kdeconnect_sms" "kdeconnect_ping" "kdeconnect_battery" "kdeconnect_connectivity_report" ];
        description = ''
          The only plugins left on for a phone paired automatically.

          SMS, and what tells whether the phone is there. The rest (files
          pushed to this machine, its clipboard, the phone's notifications and
          contacts kept here, remote input) stay off. null leaves every plugin
          as KDE Connect has it. A phone paired by hand is never changed.
        '';
      };
    };

    reconnectSeconds = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 20;
      description = ''
        How often to check that the phones are linked, in seconds.

        When one of `customDevices` is not (or no paired phone is), the
        daemon calls them again right away, so SMS start flowing within this
        many seconds of a phone being reachable. 0 turns the check off.
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Open the KDE Connect port range (1714-1764, TCP and UDP).

        The daemon picks a free port in that range for each connection, so
        the whole range must be open.
      '';
    };
  };

  config = {
    environment.systemPackages = [ smsTool ];

    systemd.tmpfiles.rules = [
      "d ${cfg.dataPath} 0750 ${cfg.user} users -"
      "d ${cfg.dataPath}/config 0750 ${cfg.user} users -"
      "d ${cfg.dataPath}/data 0750 ${cfg.user} users -"
      "d ${cfg.dataPath}/cache 0750 ${cfg.user} users -"
    ];

    # A system service, not home-manager's kdeconnect: that one waits for a
    # graphical session, which a server never has.
    systemd.services."matrix-server-kdeconnect" = {
      description = "Headless KDE Connect daemon";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      environment = {
        # QStandardPaths reads these, which is what keeps this daemon's
        # identity out of the desktop one's directory.
        XDG_CONFIG_HOME = "${cfg.dataPath}/config";
        XDG_DATA_HOME = "${cfg.dataPath}/data";
        XDG_CACHE_HOME = "${cfg.dataPath}/cache";
        HOME = cfg.dataPath;

        # kdeconnectd builds a QGuiApplication even with nothing to show, and
        # aborts at startup if it cannot open a display. offscreen gives it a
        # platform plugin that needs neither X nor Wayland.
        QT_QPA_PLATFORM = "offscreen";

        DBUS_SESSION_BUS_ADDRESS = busAddress;
      };

      serviceConfig = {
        User = cfg.user;
        Group = "users";
        # Creates and owns /run/matrix-server-kdeconnect, where the bus socket
        # lives, and clears it on stop so a stale socket cannot be connected to.
        RuntimeDirectory = "matrix-server-kdeconnect";
        RuntimeDirectoryMode = "0750";
        # Identity first: it decides who this machine *is*, and the daemon
        # reads it once at startup.
        ExecStartPre = lib.optional (cfg.identity != null) installIdentity ++ [ seedConfig ];
        ExecStart = runDaemon;
        Restart = "always";
        RestartSec = "10s";
      };
    };

    # Pairing needs the phone's request accepted within 30 seconds, so this
    # listens for it rather than looking now and then.
    systemd.services."matrix-server-kdeconnect-pair" = lib.mkIf cfg.autoPair.enable {
      description = "Pair KDE Connect with every allowed phone and tablet";
      wantedBy = [ "multi-user.target" ];
      after = [ "matrix-server-kdeconnect.service" ];
      # Stops and starts with the daemon, whose bus it talks to.
      partOf = [ "matrix-server-kdeconnect.service" ];
      environment.DBUS_SESSION_BUS_ADDRESS = busAddress;
      serviceConfig = {
        User = cfg.user;
        Group = "users";
        ExecStart = "${pairPython}/bin/python3 ${import ./pair-script.nix { inherit pkgs; }} ${lib.escapeShellArgs pairArgs}";
        Restart = "always";
        RestartSec = "10s";
      };
    };

    systemd.services."matrix-server-kdeconnect-reconnect" = lib.mkIf (cfg.reconnectSeconds > 0) {
      description = "Call the phones again when a KDE Connect link drops";
      wantedBy = [ "multi-user.target" ];
      after = [ "matrix-server-kdeconnect.service" ];
      # Stops and starts with the daemon, whose bus it talks to.
      partOf = [ "matrix-server-kdeconnect.service" ];
      serviceConfig = {
        User = cfg.user;
        Group = "users";
        ExecStart = reconnectLoop;
        Restart = "always";
        RestartSec = "10s";
      };
    };

    networking.firewall = lib.mkIf cfg.openFirewall {
      allowedTCPPortRanges = [{ from = 1714; to = 1764; }];
      allowedUDPPortRanges = [{ from = 1714; to = 1764; }];
    };
  };
}
