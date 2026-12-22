# virt-manager — virtual machines with libvirt, QEMU and the virt-manager app.
#
# How it works:
#   1. Runs the libvirt service with QEMU/KVM and a software TPM chip
#      (Windows 11 needs one).
#   2. Adds the main user to the libvirtd and kvm groups, and allows passing
#      USB devices into a virtual machine.
#
# Use it:      import it in a host: imports = [ …/modules/system/apps/virt-manager ];
# Settings:    user, the main user, in the host file
{ lib, config, pkgs, system, userName, ... }:
let
  cfg = config.programs.virt-manager;
in
{
  options.programs.virt-manager.user = lib.mkOption {
    type = lib.types.str;
    description = "The main user, who may run virtual machines (the libvirtd and kvm groups). Set it in the host file.";
  };

  config = {
    programs.virt-manager.enable = true;
    virtualisation.libvirtd = {
      enable = true;
      qemu = {
        package = pkgs.qemu_kvm;
        runAsRoot = true;
        swtpm.enable = true; # needed for TPM 2.0 (Windows 11 requirement)
      };
      # qemu = {
      #   package = pkgs.qemu_kvm;
      #   ovmf.enable = true;
      #   swtpm.enable = true;
      # };
    };

    environment.etc."qemu/bridge.conf".text = "allow virbr0";
    virtualisation.spiceUSBRedirection.enable = true;

    # Commented out to avoid cyclic dependency - network setup will be manual
    # systemd.services.libvirtd-config = {
    #   wantedBy = [ "multi-user.target" ];
    #   serviceConfig = {
    #     Type = "oneshot";
    #     RemainAfterExit = true;
    #   };
    #   script = ''
    #     ${pkgs.libvirt}/bin/virsh net-autostart default || true
    #     ${pkgs.libvirt}/bin/virsh net-start default || true
    #   '';
    # };
    users.groups.libvirtd.members = [ cfg.user ];
    users.users.${cfg.user}.extraGroups = [ "kvm" ];
    # virtualisation.spiceUSBRedirection.enable = true;
  };
}
