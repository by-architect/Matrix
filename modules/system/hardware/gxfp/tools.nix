# tools — gxfp_psk_tool, gxfp_capture and gxfp_recovery for the GXFP5130 sensor.
#
# Not optional: gxfp_psk_tool gives the sensor its key (./provision.nix), and
# without that key the driver cannot talk to the sensor at all.
{ lib, stdenv, callPackage, cmake, mbedtls }:

let
  src = callPackage ./source.nix { };
in
stdenv.mkDerivation {
  pname = "gxfp-tools";
  version = "unstable-2026-09-14";

  inherit src;
  sourceRoot = "${src.name}/libfprint/libfprint/drivers/gxfpmoc";

  nativeBuildInputs = [ cmake ];
  buildInputs = [ mbedtls ];

  cmakeFlags = [ "-DCMAKE_BUILD_TYPE=Release" ];

  installPhase = ''
    runHook preInstall
    mkdir -p $out/bin
    install -m755 gxfp_psk_tool $out/bin/
    install -m755 gxfp_capture $out/bin/
    install -m755 gxfp_recovery $out/bin/
    runHook postInstall
  '';

  meta = {
    description = "Provisioning and diagnostic tools for the Goodix GXFP5130 fingerprint sensor";
    homepage = "https://github.com/Metrohan/gxfp5130-linux";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
  };
}
