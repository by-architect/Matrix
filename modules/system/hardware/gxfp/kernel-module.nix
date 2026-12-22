# kernel-module — the gxfp kernel module, which shows the sensor as /dev/gxfp.
#
# Built for the running kernel, so ./default.nix loads it through
# config.boot.kernelPackages.callPackage, not plain pkgs.
{ lib, stdenv, callPackage, kernel }:

let
  src = callPackage ./source.nix { };
in
stdenv.mkDerivation {
  pname = "gxfp";
  version = "unstable-2026-09-14";

  inherit src;
  sourceRoot = "${src.name}/kernel";

  nativeBuildInputs = kernel.moduleBuildDependencies;

  # Upstream's own nix/package.nix passes KDIR=, but the Makefile reads
  # KERNELDIR=, so the build silently falls back to /lib/modules/$(uname -r)
  # — a path that does not exist in the Nix sandbox — and fails. Reported
  # upstream; until it is fixed, this is why we don't just import their file.
  makeFlags = [
    "KERNELDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
  ];

  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/modules/${kernel.modDirVersion}/extra
    install -m644 gxfp.ko $out/lib/modules/${kernel.modDirVersion}/extra/gxfp.ko
    runHook postInstall
  '';

  dontStrip = true;

  passthru = { inherit (kernel) modDirVersion; };

  meta = {
    description = "Kernel module for the Goodix GXFP5130 fingerprint sensor over eSPI";
    homepage = "https://github.com/Metrohan/gxfp5130-linux";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
  };
}
