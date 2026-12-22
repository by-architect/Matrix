# package — Codex as OpenAI builds it, a newer one than nixpkgs has.
#
# CLIProxyAPI's newest GPT model, gpt-6.3-astra, came with Codex 0.178; nixpkgs
# has 0.146 (NixOS 26.05) and 0.171 (unstable), which do not know it. This is
# OpenAI's own Linux build of a release (github.com/openai/codex/releases,
# codex-package-<target>.tar.gz), pinned by the checksum GitHub lists next to it.
# Its programs are static: they run as they are, nothing is patched. Left out:
# the voice helper, its one program that is not (voice is not used here).
#
# The home app (./default.nix), OpenShell's sandboxes and T3 Code's
# (modules/server/openshell, modules/server/t3code) all use this one.
# A new release: version, the hash (`nix store prefetch-file <url>`) and newestModel.
# Once nixpkgs-unstable has one that knows newestModel, use pkgs-unstable.codex instead.
{ lib, stdenvNoCC, fetchurl }:

let
  version = "0.179.0";

  # Per system: OpenAI's target name and the package's hash.
  builds = {
    x86_64-linux = {
      target = "x86_64-unknown-linux-musl";
      hash = "sha256-QVvdEVKZm21Uw2mG+48Lb88O1t/R/eq28xNyc88es88=";
    };
  };
  system = stdenvNoCC.hostPlatform.system;
  build = builds.${system} or (throw "codex ${version}: modules/home-manager/apps/codex/package.nix has no build for ${system}");
in
stdenvNoCC.mkDerivation {
  pname = "codex";
  inherit version;

  src = fetchurl {
    url = "https://github.com/openai/codex/releases/download/rust-v${version}/codex-package-${build.target}.tar.gz";
    inherit (build) hash;
  };
  # The archive holds bin/, codex-path/ and codex-resources/ side by side.
  sourceRoot = ".";

  dontConfigure = true;
  dontBuild = true;
  # Static programs, already stripped: nothing to strip or patch.
  dontStrip = true;
  dontPatchELF = true;

  # The layout codex-package.json names: codex finds its helpers (rg in
  # codex-path, bwrap in codex-resources) next to the program it really runs.
  installPhase = ''
    runHook preInstall
    mkdir -p $out/codex-resources
    cp -r bin codex-path codex-package.json $out/
    cp codex-resources/bwrap $out/codex-resources/
    runHook postInstall
  '';

  passthru = {
    # The newest model this release knows: the default model of every Codex here.
    newestModel = "gpt-6.3-astra";
  };

  meta = {
    description = "OpenAI's coding agent for the terminal (OpenAI's own build)";
    homepage = "https://github.com/openai/codex";
    license = lib.licenses.asl20;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = builtins.attrNames builds;
    mainProgram = "codex";
  };
}
