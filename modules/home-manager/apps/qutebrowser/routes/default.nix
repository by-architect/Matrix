# routes — VPN, Tor and custom DNS in qutebrowser, for one tab or for all of
# it, from the runner (Alt+Enter). ../default.nix imports it.
#
# How it works:
#   1. qutebrowser sends everything through matrix-qute-route (proxy.py), a
#      proxy on this machine (content.proxy = http://127.0.0.1:<port>/), which
#      systemd starts at the first connection (a user socket). Each page's
#      profile logs in to it, and the user name it logs in with says its way
#      out: direct, a VPN, Tor or custom DNS (the workspaces plugin answers
#      the login: ../workspaces/plugin/route.py).
#   2. The runner's "VPN for this tab" lists the VPNs in the picker
#      (route-script.nix); the tab opens again, in a temporary container of
#      its own that goes through the VPN picked, and so do the tabs it opens.
#      "Tor for this tab" does the same through Tor; "VPN and Tor off for
#      this tab" opens it again direct. The sidebar's right-click menu of a
#      tab has the same ("VPN and Tor").
#   3. "VPN for qutebrowser: on" (the picker again) and "Tor for qutebrowser:
#      on" send every other tab that way, "…: off" back direct. The choice
#      is kept (matrix-route.json in qutebrowser's data folder), and a tab
#      sent its own way keeps it after a restart too.
#   4. A VPN is OpenVPN in a network namespace of its own, made without root
#      by pasta, with matrix-qute-vpn (netns.py) inside: only the tabs sent
#      there use it, and they can use nothing else. While it is down their
#      pages fail; they never go direct. Tor is a tor process of its own,
#      or the machine's own Tor while `matrix security shield tor` has it on (a
#      second Tor inside that one would be refused).
#      Both start when a tab first wants them and stop when none has for a
#      while.
#   5. The sidebar marks each tab that goes through a VPN (a shield) or Tor
#      (an onion): green or purple when connected, yellow while connecting,
#      red when it failed (the tab's tooltip says why), gray while its tab
#      sleeps. A message says when a VPN or Tor connects or fails.
#   5b. Custom DNS: entries like /etc/hosts' ("203.0.113.7 example.com"), in
#      a hosts file of qutebrowser's own (`hostsFile`), added and removed
#      from the runner ("Custom DNS: add an entry", "…: remove an entry":
#      hosts.py, the userscript matrix-hosts). "Custom DNS for this tab" and
#      "Custom DNS for qutebrowser: on" send a tab, or every tab, that way:
#      direct, but a name with an entry goes to its address (the page's
#      own certificate is still checked for its name). The sidebar marks
#      those tabs with a blue globe. Every other tab resolves names as
#      usual.
#   6. A page that goes through a VPN or Tor gets no WebRTC (it would show
#      the real address) and no DNS prefetch (its lookups would go around the
#      proxy); downloads from such a tab, and from one with custom DNS, stay
#      in qutebrowser (not aria2c), so they go the same way. `strictWebRTC` also keeps WebRTC's UDP off the
#      other pages.
#
# The VPNs: one .ovpn file each in `ovpnFolder` (~/.local/share/qutebrowser/ovpn,
# qutebrowser's data folder, where the workspaces keep the tabs), named in the
# runner as the file is: copied in by hand, or linked there by the host
# (`ovpnFiles`). One that asks for a user name and password needs NAME.auth
# beside it (the user on the first line, the password on the second): the host
# writes it from the vault (`logins`), or the runner asks for them the first
# time and writes it. A key with a password: NAME.pass.
#
# Use it:      imported by ../default.nix; off: programs.qutebrowser.routes.enable = false;
{ config, lib, pkgs, ... }:

let
  cfg = config.programs.qutebrowser.routes;
  picker = "${config.programs.picker.package}/bin/matrix-picker";


  proxy = pkgs.writers.writePython3Bin "matrix-qute-route"
    { flakeIgnore = [ "E501" "W503" ]; }
    (builtins.readFile ./proxy.py);

  netns = pkgs.writers.writePython3Bin "matrix-qute-vpn"
    {
      libraries = [ pkgs.python3Packages.dnspython ];
      flakeIgnore = [ "E501" "W503" ];
    }
    (builtins.readFile ./netns.py);

  daemonConfig = pkgs.writeText "matrix-qute-route.json" (builtins.toJSON {
    listen = "127.0.0.1:${toString cfg.port}";
    inherit (cfg) ovpnFolder fallbackDns hostsFile;
    pasta = "${pkgs.passt}/bin/pasta";
    # A namespace of its own that reaches the internet, with nothing of this
    # machine forwarded into it and no way back to its own services.
    pastaArgs = [ "--config-net" "--quiet" "--foreground" "--no-map-gw"
                  "-t" "none" "-u" "none" "-T" "none" "-U" "none" ];
    netns = "${netns}/bin/matrix-qute-vpn";
    openvpn = "${pkgs.openvpn}/bin/openvpn";
    tor = "${pkgs.tor}/bin/tor";
  });

  # The runner's custom DNS entries (hosts.py): added, removed, listed.
  hostsScript = pkgs.writers.writePython3Bin "matrix-hosts"
    { flakeIgnore = [ "E501" "W503" ]; }
    (builtins.replaceStrings [ "@picker@" "@hosts@" ] [ picker cfg.hostsFile ]
      (builtins.readFile ./hosts.py));

  routeScript = pkgs.writeShellApplication {
    name = "matrix-route";
    runtimeInputs = [ pkgs.jq pkgs.coreutils pkgs.gnugrep ];
    text = ''
      PICKER=${lib.escapeShellArg picker}
      FOLDER=${lib.escapeShellArg cfg.ovpnFolder}
    '' + import ./route-script.nix { };
  };

  home = config.home.homeDirectory;
  inHome = lib.hasPrefix "${home}/" cfg.ovpnFolder;
in
{
  options.programs.qutebrowser.routes = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        VPN, Tor and custom DNS in qutebrowser, for one tab or for all of it,
        from the runner (Alt+Enter). Everything qutebrowser loads goes
        through matrix-qute-route, a proxy on this machine, which sends each
        tab its own way.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 9909;
      description = "The port of matrix-qute-route on 127.0.0.1 (qutebrowser's content.proxy).";
    };

    ovpnFolder = lib.mkOption {
      type = lib.types.str;
      default = "${config.xdg.dataHome}/qutebrowser/ovpn";
      defaultText = lib.literalExpression ''"''${config.xdg.dataHome}/qutebrowser/ovpn"'';
      description = ''
        Where the VPNs are: one OpenVPN .ovpn file each, named in the runner
        as the file is (NAME.auth beside one holds its user name and password).
        By default in qutebrowser's data folder, next to the workspaces' tabs.
        Read when the runner opens, so a file copied in is there at once.
      '';
    };

    ovpnFiles = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      example = lib.literalExpression ''{ "se-1.ovpn" = ./se-1.ovpn; }'';
      description = ''
        Files linked into ovpnFolder, by name: the .ovpn files and what they
        need beside them. They are copied into the Nix store, where every
        user of this machine can read them (as the repo itself is).
      '';
    };

    logins = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          user = lib.mkOption { type = lib.types.str; description = "The VPN's user name."; };
          password = lib.mkOption { type = lib.types.str; description = "The VPN's password."; };
        };
      });
      default = { };
      example = lib.literalExpression ''{ se-1 = { user = vault."se-1".user; password = vault."se-1".password; }; }'';
      description = ''
        The user name and password of each VPN that asks for them, by the name
        of its .ovpn file without .ovpn: written into ovpnFolder as NAME.auth.
        Private: set it in the host file from the vault (it lands in the Nix
        store, like every secret here).
      '';
    };

    hostsFile = lib.mkOption {
      type = lib.types.str;
      default = "${config.xdg.dataHome}/qutebrowser/matrix-hosts";
      defaultText = lib.literalExpression ''"''${config.xdg.dataHome}/qutebrowser/matrix-hosts"'';
      description = ''
        The custom DNS entries, in /etc/hosts' form: an address, then the
        names it stands for ("203.0.113.7 example.com"; *.example.com for
        every name under it). The runner adds and removes them ("Custom DNS:
        add an entry"); it can be edited by hand too. Only tabs sent through
        custom DNS use them. By default in qutebrowser's data folder.
      '';
    };

    fallbackDns = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "1.1.1.1" "9.9.9.9" ];
      description = ''
        DNS servers asked through a VPN that names none of its own. Asked
        through the tunnel, like everything else of that VPN.
      '';
    };

    strictWebRTC = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Keep WebRTC's UDP off every page, not only the ones that go through a
        VPN or Tor (those get no WebRTC at all). Calls in the other tabs then
        go over TCP through the proxy, slower, or not at all. Needs a restart
        of qutebrowser.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.ovpnFiles == { } && cfg.logins == { }) || inHome;
        message = "programs.qutebrowser.routes.ovpnFiles and logins are put into ovpnFolder, which must then be in the home folder (${home}).";
      }
    ];

    programs.qutebrowser.settings = lib.mkMerge [
      { content.proxy = "http://127.0.0.1:${toString cfg.port}/"; }
      (lib.mkIf cfg.strictWebRTC { content.webrtc_ip_handling_policy = "disable-non-proxied-udp"; })
    ];

    # The runner's lines (Alt+Enter), after the built-in ones.
    programs.qutebrowser.runnerCommands = [
      { name = "VPN for this tab"; command = "spawn --userscript matrix-route tab"; }
      { name = "Tor for this tab"; command = "ws-tab-route tor"; }
      { name = "Custom DNS for this tab"; command = "ws-tab-route dns"; }
      { name = "VPN, Tor and custom DNS off for this tab"; command = "ws-tab-route off"; }
      { name = "VPN for qutebrowser: on"; command = "spawn --userscript matrix-route all"; }
      { name = "VPN for qutebrowser: off"; command = "ws-route --only vpn off"; }
      { name = "Tor for qutebrowser: on"; command = "ws-route tor"; }
      { name = "Tor for qutebrowser: off"; command = "ws-route --only tor off"; }
      { name = "Custom DNS for qutebrowser: on"; command = "ws-route dns"; }
      { name = "Custom DNS for qutebrowser: off"; command = "ws-route --only dns off"; }
      { name = "Custom DNS: add an entry"; command = "spawn --userscript matrix-hosts add"; }
      { name = "Custom DNS: remove an entry"; command = "spawn --userscript matrix-hosts remove"; }
      { name = "Custom DNS: the entries"; command = "spawn --userscript matrix-hosts list"; }
      { name = "VPN, Tor and DNS: where everything goes"; command = "ws-route"; }
    ];

    xdg.configFile."qutebrowser/userscripts/matrix-route".source = "${routeScript}/bin/matrix-route";
    xdg.configFile."qutebrowser/userscripts/matrix-hosts".source = "${hostsScript}/bin/matrix-hosts";

    home.file = lib.mapAttrs'
      (name: source: lib.nameValuePair "${cfg.ovpnFolder}/${name}" {
        target = lib.removePrefix "${home}/" "${cfg.ovpnFolder}/${name}";
        inherit source;
      })
      cfg.ovpnFiles
    // lib.mapAttrs'
      (name: login: lib.nameValuePair "${cfg.ovpnFolder}/${name}.auth" {
        target = lib.removePrefix "${home}/" "${cfg.ovpnFolder}/${name}.auth";
        text = "${login.user}\n${login.password}\n";
      })
      cfg.logins;

    # The proxy: systemd holds its address, so qutebrowser's first page waits
    # for it to start instead of failing.
    systemd.user.sockets.matrix-qute-route = {
      Unit.Description = "The address qutebrowser goes out through (VPN and Tor per tab)";
      Socket.ListenStream = "127.0.0.1:${toString cfg.port}";
      Install.WantedBy = [ "sockets.target" ];
    };
    systemd.user.services.matrix-qute-route = {
      Unit = {
        Description = "qutebrowser's way out: direct, through a VPN or Tor, per tab";
        Requires = [ "matrix-qute-route.socket" ];
        After = [ "matrix-qute-route.socket" ];
      };
      Service = {
        ExecStart = "${proxy}/bin/matrix-qute-route ${daemonConfig}";
        Restart = "on-failure";
        RestartSec = 1;
      };
    };
  };
}
