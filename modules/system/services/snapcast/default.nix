# snapcast — sends this machine's sound to the other machines, and plays theirs (`matrix voice`).
#
# How it works:
#   1. A user service records what the speakers play (pw-record) into a pipe.
#      It runs as the user, because the sound lives in the user's PipeWire.
#   2. snapserver (Snapcast), a system service, reads the pipe and serves the
#      stream on port 1704 (control 1705). Another machine, or a phone's
#      Snapcast app, listens to it.
#   3. Snapcast keeps a buffer (1 second by default), so a slow tailnet does
#      not crackle — good for music, not for video.
#   4. The ports open only on the listed interfaces (tailscale0 by default),
#      and on the listed Wi-Fi networks while connected to one (localNetworks),
#      so a phone on the same Wi-Fi reaches it by its local address too.
#   5. It keeps itself reachable: snapserver waits for its address before
#      starting, fails (and is restarted) if it then is not listening, and a
#      timer restarts it every minute it is up but not listening. A phone that
#      lost the stream only has to reconnect; the server is always there.
#   6. The other way round, snapclient (the user service matrix-snapclient)
#      plays another machine's stream here, through PipeWire. It runs while
#      ~/.local/state/matrix/voice/listen names that machine, which
#      `matrix voice` writes; so it lasts through restarts.
#   7. While `matrix voice` sends this machine's sound away, the default output
#      is "matrix-voice", a sink with no speakers: nothing plays here, and the
#      recording above takes everything from its monitor, with the volume
#      applied, so the volume keys here still set how loud it plays there.
#   8. The user is in the audio group, so a machine nobody sits at (a server,
#      whose user has no seat session) can open its sound card and play.
#
# Use it:      import it in a host: imports = [ …/modules/system/services/snapcast ];
{ config, pkgs, lib, ... }:

let

  cfg = config.services.snapcast;

  # One `sampleFormat` drives both ends. Written twice they drift, and the
  # failure is not an error — snapserver reads whatever arrives as if it were
  # the format it expects, so a rate mismatch plays back at the wrong speed
  # and a channel mismatch swaps the ears.
  formatParts = lib.splitString ":" cfg.sampleFormat;
  rate = lib.elemAt formatParts 0;
  bits = lib.elemAt formatParts 1;
  channels = lib.elemAt formatParts 2;
  pwFormat = {
    "16" = "s16";
    "24" = "s24";
    "32" = "s32";
  }.${bits} or (throw "snapserver: sampleFormat bit depth must be 16, 24 or 32, not ${bits}");

  pipeDir = builtins.dirOf cfg.pipe;

  # No --target by default: `stream.capture.sink = true` attaches to whatever
  # the *default sink* is, and follows it when that changes. A fixed target is
  # a node name that breaks the day the docking station comes off.
  captureProps = lib.concatStringsSep " " ([
    "media.name=Snapcast"
    "node.name=snapcast-source"
  ] ++ lib.optional (cfg.target == "") "stream.capture.sink=true");

  sourceScript = pkgs.writeShellScript "matrix-snapcast-source" ''
    # The redirect blocks until snapserver opens the read end, which is the
    # behaviour we want on boot: wait rather than fail. When snapserver
    # restarts the write end breaks, pw-record exits, and Restart brings the
    # whole thing back around.
    exec ${pkgs.pipewire}/bin/pw-record \
      ${lib.optionalString (cfg.target != "") "--target ${lib.escapeShellArg cfg.target} "}\
      --properties ${lib.escapeShellArg "{ ${captureProps} }"} \
      --rate ${rate} \
      --channels ${channels} \
      --format ${pwFormat} \
      --latency ${cfg.latency} \
      --raw - > ${lib.escapeShellArg cfg.pipe}
  '';

  # A wildcard bind is available from the moment the unit can start; a
  # specific one is not, and on these hosts the address it names belongs to
  # tailscale0.
  waitsForTailscale =
    !(builtins.elem cfg.ip [ "::" "0.0.0.0" ]) && config.services.tailscale.enable;

  # Every TCP port snapserver should be listening on.
  listenPorts = [ cfg.port ]
    ++ lib.optional cfg.control.enable cfg.control.port
    ++ lib.optional cfg.http.enable cfg.http.port;

  # Exits 0 only when every port above has a listener; the argument is how
  # many seconds to keep trying. Used after start and by the watchdog,
  # because a failed bind does not stop snapserver: it logs "Cannot assign
  # requested address" and runs on with no sockets at all.
  listeningCheck = pkgs.writeShellScript "matrix-snapserver-listening" ''
    tries=''${1:-1}
    for _ in $(${pkgs.coreutils}/bin/seq "$tries"); do
      ok=1
      for port in ${lib.concatMapStringsSep " " toString listenPorts}; do
        if [ -z "$(${pkgs.iproute2}/bin/ss -Hltn "sport = :$port")" ]; then
          ok=0
        fi
      done
      [ "$ok" = 1 ] && exit 0
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "snapserver is not listening on every port (${lib.concatMapStringsSep " " toString listenPorts})" >&2
    exit 1
  '';

  # Waits up to a minute for the address snapserver binds to. Giving up
  # here is fine: Restart tries again, forever.
  waitForAddress = pkgs.writeShellScript "matrix-snapserver-wait-address" ''
    for _ in $(${pkgs.coreutils}/bin/seq 60); do
      if ${pkgs.iproute2}/bin/ip -o addr show | ${pkgs.gnugrep}/bin/grep -qF " ${cfg.ip}/"; then
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "address ${cfg.ip} is not up yet" >&2
    exit 1
  '';

  openPorts = [ cfg.port ]
    ++ lib.optional cfg.control.enable cfg.control.port
    ++ lib.optional cfg.http.enable cfg.http.port;

  # What `matrix voice` keeps in the user's home: listen (the machine this
  # one plays), speaker-paused (a pause stopped it), away (this machine's
  # sound plays elsewhere) and players-paused (the players a pause stopped).
  # This folder (under the home) and the speaker's unit are the same ones
  # `matrix voice` uses (matrix/helpers/voice-helper.nix).
  voiceDir = ".local/state/matrix/voice";
  voiceUnit = "matrix-snapclient.service";

  # Plays the machine `listen` names. Read at each start, so `matrix voice`
  # only has to rewrite the file and restart the unit.
  speakerScript = pkgs.writeShellScript "matrix-snapclient" ''
    set -u
    state="$HOME/${voiceDir}/listen"
    value() { ${pkgs.gnused}/bin/sed -n "s/^$1=//p" "$state" | ${pkgs.coreutils}/bin/head -n 1; }
    host="$(value host)"
    address="$(value address)"
    port="$(value port)"
    if [ -z "$address" ] || [ -z "$port" ]; then
      echo "$state names no address and port; matrix voice writes them" >&2
      exit 1
    fi
    case "$address" in *:*) address="[$address]" ;; esac
    echo "playing ''${host:-$address}'s sound, from $address:$port"
    exec ${pkgs.snapcast}/bin/snapclient ${lib.escapeShellArgs (
      [ "--player" "pipewire" ]
      ++ lib.optionals (cfg.speaker.output != "") [ "--soundcard" cfg.speaker.output ]
      ++ [ "--latency" (toString cfg.speaker.latency) ]
      ++ [ "--hostID" config.networking.hostName ]
      # Notices and errors: not each connection attempt's steps.
      ++ [ "--logfilter" "*:notice" ]
    )} "tcp://$address:$port"
  '';

  # The ports on a local network: a chain of our own that nixos-fw jumps to,
  # holding one accept per card that is connected to a listed network right
  # now. The firewall's own per-interface rules cannot do this: they are
  # fixed at build time, and the same Wi-Fi card is on a café's network one
  # hour and the phone's hotspot the next.
  localChain = "matrix-snapserver-local";
  localTables = [ "iptables" ] ++ lib.optional config.networking.enableIPv6 "ip6tables";
  networkManager = config.networking.networkmanager.package;

  # Rewrites the chain from what NetworkManager is connected to. Run by the
  # firewall after it (re)builds its rules, and by NetworkManager whenever a
  # connection comes up or goes down; each run looks at the whole picture, so
  # the order the events arrive in does not matter.
  localSync = pkgs.writeShellScript "matrix-snapserver-local" ''
    set -u
    PATH=${lib.makeBinPath [ config.networking.firewall.package pkgs.coreutils pkgs.gnused pkgs.util-linux pkgs.systemd networkManager ]}
    networks=(${lib.escapeShellArgs cfg.localNetworks})

    exec 9>/run/${localChain}.lock
    flock 9

    # No chain: the firewall is off or not up yet. Its start runs this again.
    for t in ${toString localTables}; do
      $t -w -n -L ${localChain} >/dev/null 2>&1 || exit 0
    done

    # At boot the firewall starts before NetworkManager: nothing is
    # connected then, and asking would only wait.
    cards=()
    if systemctl is-active --quiet NetworkManager.service; then
      # DEVICE:STATE:CONNECTION; a ':' inside a name comes escaped as '\:'.
      while IFS= read -r line; do
        card=''${line%%:*}
        rest=''${line#*:}
        state=''${rest%%:*}
        name=$(printf '%s' "''${rest#*:}" | sed 's/\\\(.\)/\1/g')
        [[ $state == connected* ]] || continue
        for network in "''${networks[@]}"; do
          if [[ $name == "$network" ]]; then
            cards+=("$card")
            echo "snapserver: open on $card ($name)"
          fi
        done
      done < <(timeout 5 nmcli -t -f DEVICE,STATE,CONNECTION device 2>/dev/null)
    fi

    for t in ${toString localTables}; do
      $t -w -F ${localChain}
      for card in "''${cards[@]}"; do
        $t -w -A ${localChain} -i "$card" -p tcp -m multiport \
          --dports ${lib.concatMapStringsSep "," toString openPorts} -j nixos-fw-accept
      done
    done
  '';
in
{
  # services.snapcast, not services.snapserver: that one is NixOS's own
  # snapserver module, which this one sets up below.
  options.services.snapcast = {
    user = lib.mkOption {
      type = lib.types.str;
      description = ''
        Whose sound is streamed: the machine's main user. It is put in the
        audio group, so its PipeWire opens the sound card (8. above).

        The source runs as a user unit, so the logged-in session decides.
      '';
    };

    stream = lib.mkOption {
      type = lib.types.str;
      default = "desktop";
      description = "Stream name, which is what a client shows in its stream list.";
    };

    pipe = lib.mkOption {
      type = lib.types.str;
      default = "/run/snapcast/${cfg.stream}";
      defaultText = lib.literalExpression ''"/run/snapcast/''${stream}"'';
      description = ''
        The named pipe the source writes and snapserver reads.

        Not under `/run/snapserver` on purpose: systemd empties that folder
        every time snapserver restarts.
      '';
    };

    ip = lib.mkOption {
      type = lib.types.str;
      default = "::";
      example = "100.64.0.11";
      description = ''
        Address to listen on, for the audio, control and HTTP ports alike.

        "::" (the default) is every interface; then only `interfaces` decides
        who can reach it. Set it to this host's tailnet address and nothing on
        another network can connect, firewall or not. A specific address also
        turns on retries at start, because tailscale0 comes up late.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 1704;
      description = "Audio port clients connect to.";
    };

    control = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Open the control port (JSON-RPC).

          On by default: it lets a client name itself, set its own volume and
          pick a stream. Snapdroid uses it too.
        '';
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 1705;
        description = "Control port.";
      };
    };

    http = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Serve the Snapweb browser client and the HTTP JSON-RPC.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 1780;
        description = "HTTP port.";
      };
    };

    interfaces = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "tailscale0" ];
      example = [ "tailscale0" "wlp0s20f3" ];
      description = ''
        Interfaces to open the ports on.

        Per interface instead of snapserver's own `openFirewall`, which would
        open them on every network, café Wi-Fi included. `[ ]` opens nothing.
      '';
    };

    localNetworks = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "Logos" "Home" ];
      description = ''
        Networks (NetworkManager connection names, as `nmcli connection`
        lists them) on which the ports also open, while connected to one.

        A phone on the same Wi-Fi, or with this machine on its hotspot, then
        connects to the local address, without Tailscale in between: less
        delay, and no mobile data used. Any other network stays closed.
        Needs `ip` left at "::", NetworkManager, and the iptables firewall.
      '';
    };

    sampleFormat = lib.mkOption {
      type = lib.types.str;
      default = "48000:16:2";
      description = ''
        Audio format as rate:bits:channels, for capture and stream.

        The default, 48 kHz 16-bit stereo, is what PipeWire uses, so nothing
        is resampled.
      '';
    };

    codec = lib.mkOption {
      type = lib.types.enum [ "flac" "pcm" "ogg" "opus" ];
      default = "flac";
      description = ''
        Audio codec on the network.

        The choices: `flac` is lossless at about half the size (the default);
        `pcm` uses more bandwidth for a little less delay; `opus` is for a
        very thin link.
      '';
    };

    bufferMs = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1000;
      description = ''
        End-to-end buffer, in milliseconds.

        This is the delay you hear, and what smooths over a slow or lossy
        tailnet; lower it and the stream starts dropping out.
      '';
    };

    latency = lib.mkOption {
      type = lib.types.str;
      default = "100ms";
      description = "PipeWire capture latency for the source, as a pw-record time span.";
    };

    target = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "alsa_output.pci-0000_00_1f.3.analog-stereo.monitor";
      description = ''
        A specific PipeWire node to capture.

        Empty (the default) follows the default output instead, which is what
        you want unless one fixed output is the point. `matrix voice` needs it
        empty: it sends the sound away by changing the default output.
      '';
    };

    awaySink = lib.mkOption {
      type = lib.types.str;
      default = "matrix-voice";
      description = ''
        Name of the speakerless output that is the default while `matrix voice`
        sends this machine's sound to another machine.
      '';
    };

    speaker = {
      output = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "alsa_output.pci-0000_00_1f.3.analog-stereo";
        description = ''
          The PipeWire output another machine's sound plays on here.

          Empty (the default) is the default output. Name one when the
          speakers are not the default, like a server's HDMI or analog jack;
          `snapclient --player pipewire --list` names them.
        '';
      };

      latency = lib.mkOption {
        type = lib.types.int;
        default = 0;
        description = ''
          Milliseconds this machine's speakers lag behind, for snapclient to
          make up (a Bluetooth speaker: 150 to 250).

          Only matters when several machines play the same sound at once.
        '';
      };
    };

    ignorePlayers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "mpd" ];
      description = ''
        Media players `matrix voice pause` leaves alone here, by their MPRIS
        name (`playerctl -l`).

        "mpd" by default: on these machines that is mpd-mpris, which drives
        the phone's MPD, whose sound is the phone's and not this machine's.
      '';
    };
  };

  config = {
    assertions = lib.optionals (cfg.localNetworks != [ ]) [
      {
        assertion = builtins.elem cfg.ip [ "::" "0.0.0.0" ];
        message = ''
          services.snapcast.localNetworks needs ip = "::":
          bound to ${cfg.ip} only, it cannot answer on a local address.
        '';
      }
      {
        assertion = config.networking.networkmanager.enable;
        message = ''
          services.snapcast.localNetworks names
          NetworkManager connections, and NetworkManager is off here.
        '';
      }
      {
        assertion = !config.networking.nftables.enable;
        message = ''
          services.snapcast.localNetworks writes iptables
          rules, and this host uses nftables.
        '';
      }
    ];

    environment.systemPackages = [ pkgs.snapcast ];

    # PipeWire, which has the sound card, runs as the user; logind gives the
    # card only to a seat's session, and a server's user has none. In the
    # audio group the user's PipeWire opens it anyway.
    users.users.${cfg.user}.extraGroups = [ "audio" ];

    # Where this machine's sound goes while `matrix voice` sends it away (7.
    # above). Never the default by itself: its priority is below every real
    # output's, so only `matrix voice` makes it the default.
    services.pipewire.extraConfig.pipewire."90-matrix-voice" = {
      "context.objects" = [
        {
          factory = "adapter";
          args = {
            "factory.name" = "support.null-audio-sink";
            "node.name" = cfg.awaySink;
            "node.description" = "Another machine (matrix voice)";
            "media.class" = "Audio/Sink";
            "audio.position" = [ "FL" "FR" ];
            "monitor.channel-volumes" = true;
            "priority.session" = 1;
            "priority.driver" = 1;
          };
        }
      ];
    };

    # `p` and not `p+`: p+ recreates the pipe on every tmpfiles run, and
    # tmpfiles runs on every switch, so a rebuild would cut a playing stream.
    systemd.tmpfiles.rules = [
      "d ${pipeDir} 0755 root root -"
      "p ${cfg.pipe} 0666 root root -"
    ];

    services.snapserver = {
      enable = true;
      # openFirewall stays off; `interfaces` above does this instead.
      settings = {
        stream = {
          # mode=read, because the pipe is ours: snapserver's own create mode
          # would make it 0644 under its dynamic user and lock the session out.
          source = "pipe://${cfg.pipe}?name=${cfg.stream}&mode=read";
          sampleformat = cfg.sampleFormat;
          codec = cfg.codec;
          buffer = cfg.bufferMs;
        };
        tcp-streaming = {
          enabled = true;
          bind_to_address = cfg.ip;
          port = cfg.port;
        };
        tcp-control = {
          enabled = cfg.control.enable;
          bind_to_address = cfg.ip;
          port = cfg.control.port;
        };
        http = {
          enabled = cfg.http.enable;
          bind_to_address = cfg.ip;
          port = cfg.http.port;
        };
      };
    };

    systemd.services.snapserver = {
      # The pipe has to exist before snapserver opens it in read mode, and a
      # bound address has to exist before it can be bound at all.
      after = [ "systemd-tmpfiles-setup.service" ]
        ++ lib.optional waitsForTailscale "tailscaled.service";
      wants = lib.optional waitsForTailscale "tailscaled.service";

      # Ordering after tailscaled is not enough: the daemon starting is not
      # the address being up. Worse, a bind that fails does not stop
      # snapserver — it logs EADDRNOTAVAIL and keeps running with nothing
      # listening, so Restart never fires and phones get "connection
      # refused" until someone restarts it by hand. So: wait for the address
      # first, check the ports after, and count either failing as a failed
      # start. Restart always, with no start limit, so it never gives up.
      startLimitIntervalSec = 0;
      serviceConfig = {
        ExecStartPre = lib.mkIf waitsForTailscale [ "${waitForAddress}" ];
        ExecStartPost = [ "${listeningCheck} 15" ];
        Restart = lib.mkForce "always";
        RestartSec = "5s";
      };
    };

    # Catches what the start checks cannot: snapserver losing its sockets
    # later, or a start that slipped through. Every minute, if it should be
    # running but is not listening, restart it.
    systemd.services.matrix-snapserver-watchdog = {
      description = "Restart snapserver when it is not listening";
      serviceConfig.Type = "oneshot";
      script = ''
        if ${pkgs.systemd}/bin/systemctl is-active --quiet snapserver.service \
           && ! ${listeningCheck} 3; then
          echo "snapserver is up but not listening; restarting it"
          ${pkgs.systemd}/bin/systemctl restart snapserver.service
        fi
      '';
    };
    systemd.timers.matrix-snapserver-watchdog = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = "1min";
      };
    };

    networking.firewall.interfaces =
      lib.genAttrs cfg.interfaces (_: { allowedTCPPorts = openPorts; });

    # The chain is made empty with every firewall (re)start, then filled from
    # the connections of the moment. Its jump goes after the firewall's own
    # accepts and before its final refuse.
    networking.firewall.extraCommands = lib.mkIf (cfg.localNetworks != [ ]) ''
      ip46tables -N ${localChain} 2>/dev/null || true
      ip46tables -F ${localChain}
      ip46tables -A nixos-fw -j ${localChain}
      ${localSync} || true
    '';

    networking.networkmanager.dispatcherScripts = lib.mkIf (cfg.localNetworks != [ ]) [
      {
        type = "basic";
        source = pkgs.writeShellScript "matrix-snapserver-local-dispatch" ''
          case "$2" in
            up|down) exec ${localSync} ;;
          esac
        '';
      }
    ];

    # A user unit, not a system one: PipeWire's socket lives in the user's
    # runtime directory and root has no standing to reach into it. The user's
    # `linger` (in the host file) is what makes this start at boot rather than at login.
    systemd.user.services.matrix-snapcast-source = {
      description = "Snapcast source — desktop audio into the snapserver pipe";
      after = [ "pipewire.service" ];
      wants = [ "pipewire.service" ];
      wantedBy = [ "default.target" ];
      # It exits whenever snapserver restarts, and at boot until PipeWire has
      # an output; it must never be given up on.
      startLimitIntervalSec = 0;

      serviceConfig = {
        Type = "simple";
        ExecStart = "${sourceScript}";
        Restart = "always";
        RestartSec = "2s";
        # Set explicitly: journalctl -u cannot match user units from outside
        # the session, while -t matches either way.
        SyslogIdentifier = "matrix-snapcast-source";
      };
    };

    # The speaker (6. above): another machine's sound, played here. Started
    # and stopped by `matrix voice`; at boot it starts only while `listen`
    # names a machine and no pause stopped it.
    systemd.user.services.${lib.removeSuffix ".service" voiceUnit} = {
      description = "Snapcast speaker — another machine's sound, played here (matrix voice)";
      after = [ "pipewire.service" ];
      wants = [ "pipewire.service" ];
      wantedBy = [ "default.target" ];
      # snapclient waits for a machine that is away by itself, trying again
      # every second; it only exits when PipeWire goes, and then it must come
      # back.
      startLimitIntervalSec = 0;
      unitConfig.ConditionPathExists = [
        "%h/${voiceDir}/listen"
        "!%h/${voiceDir}/speaker-paused"
      ];

      serviceConfig = {
        Type = "simple";
        ExecStart = "${speakerScript}";
        Restart = "always";
        RestartSec = "3s";
        SyslogIdentifier = "matrix-snapclient";
        # Each try that fails writes two lines, every second: the phone's MPD
        # takes no listener while it is paused. Enough to see why, no more.
        LogRateLimitIntervalSec = "10min";
        LogRateLimitBurst = 60;
      };
    };
  };
}
