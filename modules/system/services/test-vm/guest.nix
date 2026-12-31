# A separate NixOS evaluation. Never extend the host's modules, users or secrets.
{ lib, modulesPath, pkgs, ... }:
{
  imports = [ (modulesPath + "/virtualisation/qemu-vm.nix") ];
  networking.hostName = "matrix-test";
  # The service cannot reach private or loopback DNS servers on the host.
  networking.nameservers = [ "9.9.9.9" "1.1.1.1" ];
  networking.dhcpcd.extraConfig = "nohook resolv.conf";
  system.stateVersion = "26.11";

  virtualisation = {
    graphics = false;
    useNixStoreImage = true;
    writableStore = true;
    writableStoreUseTmpfs = false;
    sharedDirectories = lib.mkForce { };
    # QEMU runs in a private directory. Only the local socket proxy can reach SSH.
    qemu.networkingOptions = lib.mkForce [
      "-device virtio-net-pci,netdev=build"
      "-netdev user,id=build,ipv6=off,hostfwd=unix:ssh.sock-:22"
    ];
    credentials."ssh.authorized_keys.root" = {
      source = "/var/lib/matrix-test-access/id.pub";
      mechanism = "fw_cfg";
    };
  };
  boot.initrd.kernelModules = [ "qemu_fw_cfg" ];
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      DisableForwarding = true;
    };
  };

  nix = {
    settings.experimental-features = [ "nix-command" "flakes" ];
    channel.enable = false;
    nixPath = [ "nixpkgs=${pkgs.path}" ];
    registry.nixpkgs.to = { type = "path"; path = "${pkgs.path}"; };
  };
  environment.systemPackages = with pkgs; [ git jq python3 ripgrep shellcheck vim ];
  systemd.tmpfiles.rules = [ "d /work 0700 root root -" ];
}
