# kernel-module — the gxfp kernel module, which shows the sensor as /dev/gxfp.
#
# Built for the running kernel, so ./default.nix loads it through
# config.boot.kernelPackages.callPackage, not plain pkgs.
{ lib, stdenv, callPackage, kernel, kernelModuleMakeFlags }:

let
  src = callPackage ./source.nix { };
  kernelBuild = "${kernel.dev}/lib/modules/${kernel.modDirVersion}/build";
in
stdenv.mkDerivation {
  pname = "gxfp";
  version = "unstable-2026-09-14";

  inherit src;
  sourceRoot = "${src.name}/kernel";

  nativeBuildInputs = kernel.moduleBuildDependencies;

  # kernelModuleMakeFlags builds with the kernel's own compiler and, since
  # NixOS 26.11, carries its module signing step (cmd_sign).
  #
  # Upstream's own nix/package.nix passes KDIR=, but the Makefile reads
  # KERNELDIR=, so the build silently falls back to /lib/modules/$(uname -r)
  # — a path that does not exist in the Nix sandbox — and fails. Reported
  # upstream; until it is fixed, this is why we don't just import their file.
  makeFlags = kernelModuleMakeFlags ++ [
    "KERNELDIR=${kernelBuild}"
    "INSTALL_MOD_PATH=${placeholder "out"}"
    "INSTALL_MOD_DIR=extra"
  ];

  # The kernel's own modules_install, as upstream's Makefile has no install
  # target: it signs gxfp.ko and writes its certificate, gxfp.ko.cer. Since
  # NixOS 26.11 the system's module tree collects every extra module's
  # certificate and fails without one ("cat: extra/gxfp.ko.cer: No such file
  # or directory"), so copying the .ko by hand no longer works.
  installTargets = [ "modules_install" ];
  installFlags = [ "-C" kernelBuild "M=$(PWD)" ];

  # The signature sits at the end of the file, and a later strip would cut it
  # off: modules_install already strips the module (INSTALL_MOD_STRIP) before
  # signing it.
  dontStrip = true;

  passthru = { inherit (kernel) modDirVersion; };

  meta = {
    description = "Kernel module for the Goodix GXFP5130 fingerprint sensor over eSPI";
    homepage = "https://github.com/Metrohan/gxfp5130-linux";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
  };
}
