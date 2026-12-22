# package — the `openshell` command: NVIDIA's own static build of one release.
#
# nixpkgs' openshell is older than the 0.1 gateway modules/server/openshell
# runs (26.05 has 0.0.36), and the command and the gateway must be the same
# release. A new release is the version and hash here (the hash of its
# openshell-x86_64-unknown-linux-musl.tar.gz, in openshell-checksums-sha256.txt
# on the release page) and the images in modules/server/openshell/images.nix;
# the server stops the build while the two differ.
{ lib, stdenvNoCC, fetchurl }:

stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "openshell";
  version = "0.1.8";

  src = fetchurl {
    url = "https://github.com/NVIDIA/OpenShell/releases/download/v${finalAttrs.version}/openshell-x86_64-unknown-linux-musl.tar.gz";
    hash = "sha256-h/XEHTltzTa0wwp7Xm9BZDplbLMagrDtuwAxnJpxnC0=";
  };

  # The archive holds the one binary, at its top.
  sourceRoot = ".";
  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 openshell $out/bin/openshell
    runHook postInstall
  '';

  meta = {
    description = "Command line of NVIDIA OpenShell, the sandbox runtime for AI agents";
    homepage = "https://github.com/NVIDIA/OpenShell";
    license = lib.licenses.asl20;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "openshell";
  };
})
