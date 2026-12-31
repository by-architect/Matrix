# Run in the reserved guest with matrix-test test visual or matrix-test test network.
{ pkgs ? import <nixpkgs> { } }:
let
  test = settings: pkgs.testers.runNixOSTest (settings // {
    # Nested KVM is optional. The driver can fall back to emulation.
    requiredFeatures.kvm = false;
  });
in {
  visual = test {
    name = "matrix-test-visual";
    enableOCR = true;
    nodes.desktop = { pkgs, ... }: {
      imports = [ (import ../modules/system/services/test-vm/profile.nix "desktop") ];
      environment.systemPackages = [ pkgs.zenity ];
    };
    testScript = ''
      desktop.start()
      desktop.wait_for_x()
      desktop.wait_for_file("/home/tester/.Xauthority")
      desktop.succeed("xauth merge /home/tester/.Xauthority")
      desktop.wait_for_window("Desktop")
      desktop.succeed("sudo -u tester sudo -n true")
      desktop.fail("pgrep -u tester -f '^xfce4-screensaver'")
      desktop.succeed("sudo -u tester env DISPLAY=:0 XAUTHORITY=/home/tester/.Xauthority XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus zenity --entry --text='Enter build name' >/tmp/result 2>/tmp/errors &")
      desktop.wait_for_text("Enter build name")
      desktop.screenshot("desktop")
      desktop.send_chars("matrix")
      desktop.send_key("ret")
      desktop.wait_until_succeeds("grep -qx matrix /tmp/result")
    '';
  };
  network = test {
    name = "matrix-test-network";
    nodes = {
      server = {
        services.nginx.enable = true;
        services.nginx.virtualHosts.localhost.locations."/".return = "200 'ready'";
        networking.firewall.allowedTCPPorts = [ 80 ];
      };
      client = { };
    };
    testScript = ''
      start_all()
      server.wait_for_unit("nginx.service")
      client.wait_for_unit("multi-user.target")
      client.wait_until_succeeds("curl -fsS http://server/ | grep -qx ready")
    '';
  };
}
