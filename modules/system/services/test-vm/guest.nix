# Only guest modules enter this evaluation. No host users, vault or filesystem.
{ lib, modulesPath, pkgs, ... }:
{
  imports = [ (modulesPath + "/virtualisation/qemu-vm.nix") ];
  networking.hostName = "matrix-test";
  networking.nameservers = [ "9.9.9.9" "1.1.1.1" ];
  networking.dhcpcd.extraConfig = "nohook resolv.conf";
  system.stateVersion = "26.11";

  virtualisation = {
    graphics = lib.mkDefault false;
    qemu.enableSharedMemory = false;
    qemu.guestAgent.enable = true;
    sharedDirectories = lib.mkForce { };
    mountHostNixStore = false;
    # The manager supplies one immutable EROFS image per guest closure.
    # Keep the writable layer and the Nix database on this instance's disk.
    writableStore = true;
    writableStoreUseTmpfs = false;
    fileSystems = {
      "/nix/.ro-store" = {
        device = "/dev/disk/by-label/nix-store";
        fsType = "erofs";
        neededForBoot = true;
        options = [ "ro" ];
      };
      "/nix/store".overlay = {
        lowerdir = [ "/nix/.ro-store" ];
        upperdir = "/nix/.rw-store/upper";
        workdir = "/nix/.rw-store/work";
      };
    };
    qemu.options = [ "-fw_cfg name=opt/matrix.pub,file=id.pub" ];
  };

  boot.initrd.kernelModules = [ "qemu_fw_cfg" ];
  # Only the current reservation's public key is accepted after a restart.
  systemd.services.sshd.preStart = ''
    cat /sys/firmware/qemu_fw_cfg/by_name/opt/matrix.pub/raw > /run/matrix.pub
  '';
  services.openssh = {
    enable = true;
    authorizedKeysFiles = lib.mkForce [ "/run/matrix.pub" ];
    settings = {
      AllowUsers = [ "root" ];
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      DisableForwarding = true;
    };
  };

  # The network profile adds a point-to-point NIC, separate from QEMU NAT.
  systemd.services.test-link = {
    wantedBy = [ "multi-user.target" ];
    before = [ "sshd.service" ];
    unitConfig.ConditionKernelCommandLine = "matrix.node";
    path = [ pkgs.iproute2 ];
    serviceConfig.Type = "oneshot";
    script = ''
      for word in $(cat /proc/cmdline); do
        case "$word" in
          matrix.node=[12])
            for _ in {1..20}; do
              if [ -e /sys/class/net/eth1 ]; then break; fi
              sleep 0.25
            done
            ip link set eth1 up
            ip address replace "192.168.76.''${word#*=}/24" dev eth1
            ;;
        esac
      done
    '';
  };
  networking.dhcpcd.denyInterfaces = [ "eth1" ];

  nix = {
    settings.experimental-features = [ "nix-command" "flakes" ];
    channel.enable = false;
    nixPath = [ "nixpkgs=${pkgs.path}" ];
    registry.nixpkgs.to = { type = "path"; path = "${pkgs.path}"; };
  };
  environment.systemPackages = with pkgs; [ git jq python3 ripgrep shellcheck vim ];
  systemd.tmpfiles.rules = [ "d /work 0700 root root -" ];
}
