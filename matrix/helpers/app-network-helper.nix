# app-network-helper — sends a user app through the DPI proxy, from the host file.
#
# How it works:
#   1. Every app (modules/home-manager/apps) installs its `package` option.
#      A host file routes an app by setting that option to a copy made here:
#        programs.<app>.package = appNetwork.wrap { proxy = true; } pkgs.<app>;   through the DPI proxy
#   2. `wrap { proxy; } <package>` gives a copy whose programs and desktop
#      entries start with --proxy-server (the DPI proxy's), or the package
#      unchanged when it is off.
#   3. It stops the build when the host asks for a proxy it does not run,
#      rather than installing an app that silently goes direct.
#   4. Only for apps that take --proxy-server: Chromium and Electron apps
#      (Discord, AnythingLLM). Any other app ignores the flag and goes direct.
#      For everything at once there is Tor (matrix/system/tor).
#
# The wrapping itself lives with the proxy (services.dpi-proxy.wrap); this
# reaches it through the host's config, there when the host imports it.
#
# Use it in a host file:
#   appNetwork = import ../../matrix/helpers/app-network-helper.nix { inherit lib; osConfig = config; };   (in its let)
#   home-manager.users.${user}.programs.discord.package = appNetwork.wrap { proxy = true; } pkgs.discord;
{ lib, osConfig ? { } }:

let
  dpiProxy = osConfig.services.dpi-proxy or { };
in
{
  # The package the app should install.
  wrap = { proxy ? false }: pkg:
    let name = lib.getName pkg; in
    if proxy then
      (dpiProxy.wrap or (throw ''
        appNetwork.wrap ${name}: `proxy` is on, but this host runs no DPI proxy. Import it:
          imports = [ …/modules/system/services/dpi-proxy ];   (it listens on 127.0.0.1)
      '')) pkg
    else pkg;
}
