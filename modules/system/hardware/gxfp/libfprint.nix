# libfprint — libfprint with the GXFP5130 driver and the SIGFM matcher.
#
# The sensor only returns an 80x64 picture; matching it is the computer's
# job, which is why this needs OpenCV. Only fprintd is built against it
# (./default.nix); the rest of the system keeps the normal libfprint.
{ lib
, stdenv
, callPackage
, pkg-config
, meson
, ninja
, cmake
, python3
, gusb
, pixman
, glib
, gobject-introspection
, cairo
, libgudev
, udevCheckHook
, gtk-doc
, docbook-xsl-nons
, docbook_xml_dtd_43
, openssl
, mbedtls
, opencv4
, doctest
, nss
}:

let
  src = callPackage ./source.nix { };
in
stdenv.mkDerivation {
  pname = "libfprint-gxfp";
  version = "unstable-2026-09-14";

  outputs = [ "out" "devdoc" ];

  inherit src;
  sourceRoot = "${src.name}/libfprint";

  postPatch = ''
    patchShebangs \
      tests/unittest_inspector.py \
      tests/virtual-image.py \
      tests/umockdev-test.py \
      tests/test-generated-hwdb.sh
  '';

  nativeBuildInputs = [
    pkg-config
    meson
    ninja
    cmake
    gtk-doc
    docbook-xsl-nons
    docbook_xml_dtd_43
    gobject-introspection
    udevCheckHook
    # tests/meson.build runs unittest_inspector.py over virtual-image.py at
    # *configure* time, and that script imports gi — so the python carrying
    # pygobject3 has to be here, not in nativeInstallCheckInputs. nixpkgs'
    # own libfprint gets it by accident, via doInstallCheck pulling those
    # inputs onto PATH; with tests off, nothing would.
    (python3.withPackages (p: with p; [ pygobject3 ]))
  ];

  buildInputs = [
    gusb
    pixman
    glib
    cairo
    libgudev
    openssl
    mbedtls
    opencv4
    doctest
    nss
  ];

  mesonFlags = [
    "-Dudev_rules_dir=${placeholder "out"}/lib/udev/rules.d"
    "-Ddrivers=all"
    "-Dudev_hwdb_dir=${placeholder "out"}/lib/udev/hwdb.d"
  ];

  postInstall = ''
    install -Dm644 ../libfprint/sigfm/sigfm.hpp "$out/include/libfprint-2/sigfm/sigfm.hpp"
  '';

  # The suite wants a seat, a udev stack and umockdev; it is not what this
  # build is here to prove — gxfp_capture already did that against the real
  # sensor.
  doCheck = false;

  meta = {
    description = "libfprint with the Goodix GXFP5130 driver and the SIGFM matcher";
    homepage = "https://github.com/Metrohan/gxfp5130-linux";
    license = lib.licenses.lgpl21Only;
    platforms = lib.platforms.linux;
  };
}
