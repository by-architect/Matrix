# dpi-proxy — a local proxy that gets blocked sites past the provider's filter,
# for chosen apps and containers only.
#
# How it works:
#   1. Runs byedpi (ciadpi) as a SOCKS5 proxy. The provider blocks Discord by
#      the site name sent at the start of each secure connection; DNS is not
#      involved (it already returns the right addresses). byedpi splits that
#      first part of the connection (`method`), and the filter does not put
#      it back together, so the name gets through.
#   2. Only what is pointed at it uses it: an app the host file wraps with
#      { proxy = true; } (for Chromium and Electron apps like Discord; matrix/helpers/app-network-helper.nix)
#      installs a copy that starts with --proxy-server
#      (`wrap`), and a container is given `url` (the Discord bridge).
#   3. Nothing is hidden: the provider still sees which addresses are used.
#      No account, no outside server, no speed cost. Voice and video, which
#      go over UDP, do not pass through a SOCKS proxy and go direct.
#
# Use it:      import it in a host: imports = [ …/modules/system/services/dpi-proxy ];
#              and send an app through it, in the host's home-manager.users.<user> (with the app imported):
#              programs.discord.package = appNetwork.wrap { proxy = true; } pkgs.discord;
{ config, pkgs, lib, ... }:

let
  cfg = config.services.dpi-proxy;

  # A package whose programs and desktop entries all start with
  # --proxy-server. lndir rather than symlinkJoin: bin/ and
  # share/applications/ must be real folders so one file in them can be
  # replaced.
  wrapProxy = pkg:
    pkgs.runCommand "${lib.getName pkg}-dpi-proxy"
      {
        nativeBuildInputs = [ pkgs.makeWrapper pkgs.lndir ];
        meta = (pkg.meta or { }) // {
          description = "${pkg.meta.description or (lib.getName pkg)} (through the DPI proxy)";
        };
        passthru = (pkg.passthru or { }) // { unwrapped = pkg; };
      } ''
      mkdir -p "$out"
      lndir -silent "${pkg}" "$out"

      for link in "$out"/bin/*; do
        [ -L "$link" ] || continue
        target="$(readlink -f "$link")"
        [ -x "$target" ] && [ -f "$target" ] || continue
        rm "$link"
        makeWrapper "$target" "$link" --add-flags "--proxy-server=${cfg.url}"
      done

      # A launcher reads Exec= out of the .desktop file, which still points at
      # the unwrapped program: clicking the icon would start it without the
      # proxy, blocked, while typing its name started it with it.
      if [ -d "$out/share/applications" ]; then
        for entry in "$out"/share/applications/*.desktop; do
          [ -L "$entry" ] || continue
          src="$(readlink -f "$entry")"
          rm "$entry"
          sed "s|${pkg}/|$out/|g" "$src" > "$entry"
        done
      fi
    '';
in
{
  options.services.dpi-proxy = {
    package = lib.mkPackageOption pkgs "byedpi" { };

    listen = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      example = "172.17.0.1";
      description = ''
        Address the proxy listens on.

        127.0.0.1 is this machine's own programs only. A container cannot
        reach that; for containers use Docker's bridge address (docker0,
        172.17.0.1 by default), which containers on any Docker network
        reach. Never opened in the firewall: it is not meant for other
        machines.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 1080;
      description = "Port of the SOCKS5 proxy.";
    };

    method = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "--tlsrec" "1+s" ];
      example = [ "--disoob" "1" ];
      description = ''
        How byedpi gets the site name past the filter (its options).

        `--tlsrec 1+s` splits the first TLS record at the site name. Tested
        on 2026-10-11 on the laptop's and mjolnir's connections against
        discord.com, the QR-login and message gateways (WebSocket) and the
        CDN: 20 of 20 on both. `--disoob 1` did as well; `--oob 1` mostly;
        `--split`, `--disorder` and `--fake` did not get through. If the
        provider changes its filter, try those again with `ciadpi`.
      '';
    };

    url = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "socks5://${cfg.listen}:${toString cfg.port}";
      description = "The proxy's address, for an app's or a container's proxy setting.";
    };

    wrap = lib.mkOption {
      type = lib.types.functionTo lib.types.package;
      default = wrapProxy;
      readOnly = true;
      internal = true;
      description = ''
        Turns a package into a copy that always starts with --proxy-server.

        What the host file installs for an app it wraps with { proxy = true; } (app-network-helper). For
        Chromium and Electron apps, which take that flag. Needs `listen` on
        an address this machine's programs reach (127.0.0.1).
      '';
    };
  };

  config = {
    systemd.services.matrix-dpi-proxy = {
      description = "DPI proxy (byedpi) on ${cfg.url}";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      # A Docker bridge address only exists once Docker has made docker0;
      # until then the bind fails and the restart below tries again.
      after = [ "network-online.target" ] ++ lib.optional config.virtualisation.docker.enable "docker.service";
      serviceConfig = {
        ExecStart = lib.escapeShellArgs
          ([ (lib.getExe cfg.package) "-i" cfg.listen "-p" (toString cfg.port) ] ++ cfg.method);
        SyslogIdentifier = "matrix-dpi-proxy";
        Restart = "always";
        RestartSec = "5s";
        # It only relays connections: no files, no privileges.
        DynamicUser = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
        RestrictNamespaces = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
      };
    };
  };
}
