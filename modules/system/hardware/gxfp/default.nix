# gxfp — the driver for this laptop's Goodix GXFP5130 fingerprint sensor.
#
# How it works:
#   1. Stock NixOS cannot see this sensor (it is not on USB), so this builds
#      the missing parts from github.com/Metrohan/gxfp5130-linux: a kernel
#      module (/dev/gxfp), its tools, and libfprint + fprintd with its driver.
#   2. At boot, gives the sensor its key, `psk` (./provision.nix).
#   3. Puts the saved fingers, `enrollments`, back when there are none
#      (./enrollments.nix), so a fresh install takes a finger right away.
#
# Use it:      import it in a host: imports = [ …/modules/system/hardware/gxfp ];
#              (it brings fingerprint.nix with it)
# Settings:    hardware.gxfp.psk and hardware.gxfp.enrollments, in the host
#              file from the vault
{ config, pkgs, lib, ... }:

let
  # Per-kernel, so it comes from kernelPackages rather than from pkgs — a
  # kernel bump rebuilds the module instead of silently keeping a .ko whose
  # vermagic no longer matches.
  gxfp-module = config.boot.kernelPackages.callPackage ./kernel-module.nix { };

  gxfp-tools = pkgs.callPackage ./tools.nix { };
  libfprint-gxfp = pkgs.callPackage ./libfprint.nix { };

  # nixpkgs' fprintd, rebuilt against the fork — but pinned back to 1.94.4.
  # The fork carries libfprint 1.94.5 (the 2022 release it branched from), and
  # fprintd 1.94.5 requires libfprint-2 >= 1.94.9, so the stock pair refuses
  # to configure: "Invalid version, need >=1.94.9 found 1.94.5". 1.94.4 is the
  # release of that era and is what upstream's own packaging pins.
  #
  # Two things nixpkgs adds for 1.94.5 come off with it: the flaky-test patch
  # (written against 1.94.5's tree) and the test suite itself, which wants a
  # seat and a PAM harness. The device was proven with gxfp_capture instead.
  fprintd-gxfp = (pkgs.fprintd.override { libfprint = libfprint-gxfp; }).overrideAttrs (_: {
    version = "1.94.4";
    src = pkgs.fetchFromGitLab {
      domain = "gitlab.freedesktop.org";
      owner = "libfprint";
      repo = "fprintd";
      rev = "v1.94.4";
      hash = "sha256-B2g2d29jSER30OUqCkdk3+Hv5T3DA4SUKoyiqHb8FeU=";
    };
    patches = [ ];
    doCheck = false;
  });
in
{
  # The fingerprint daemon this driver plugs into comes with it.
  imports = [ ../fingerprint.nix ./provision.nix ./enrollments.nix ];

  config = {

    boot.extraModulePackages = [ gxfp-module ];
    boot.kernelModules = [ "gxfp" ];

    services.fprintd.package = fprintd-gxfp;
    environment.systemPackages = [ gxfp-tools ];

    # Two jobs in one rule. uaccess hands the node to whoever is logged in at the
    # seat — the module creates it root-only — and SYSTEMD_WANTS starts
    # provisioning the moment the device exists, whether that is at boot or from
    # loading the module by hand. TAG+="systemd" is what makes the second half
    # work: without it udev never tells systemd about this device.
    services.udev.extraRules = ''
      SUBSYSTEM=="misc", KERNEL=="gxfp", MODE="0660", TAG+="uaccess", TAG+="systemd", ENV{SYSTEMD_WANTS}+="gxfp-provision.service"
    '';

    # fprintd's unit ships a DeviceAllow allowlist — char-usb_device, char-spi,
    # char-hidraw, /dev/cros_fp — and /dev/gxfp is a misc char device that
    # matches none of them, so the daemon is denied the node it just gained a
    # driver for. A drop-in rather than a unit definition: DeviceAllow
    # accumulates across drop-ins, so this adds to that list instead of
    # replacing the packaged unit wholesale.
    systemd.services.fprintd = {
      overrideStrategy = "asDropin";
      serviceConfig.DeviceAllow = [ "/dev/gxfp rw" ];
    };
  };
}
