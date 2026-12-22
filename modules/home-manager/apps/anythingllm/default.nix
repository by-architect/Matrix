# anythingllm — the AnythingLLM desktop app (an AI chat app).
#
# How it works:
#   1. Downloads the AppImage, pinned by hash, and wraps it to run on NixOS.
#   2. Fixes its menu entry and icon, so it shows up in the app launcher.
#   3. Puts two Prisma engine files where the app looks for them. Without
#      them it tries to download a NixOS build that does not exist, and crashes.
#   4. Installs `package`: that build, unless the host file sets a copy of it
#      that goes through the VPN or the DPI proxy.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/anythingllm ];
{ config, pkgs, lib, ... }:

let
  cfg = config.programs.anythingllm;
  pname = "anythingllm-desktop";
  version = "1.16.0";

  # The download address always points at the latest release, so the hash
  # pins one build. To update: run nix-prefetch-url on the url below, and set
  # `version` to the X-AppImage-Version in the AppImage's desktop entry.
  src = pkgs.fetchurl {
    url = "https://cdn.anythingllm.com/latest/AnythingLLMDesktop.AppImage";
    hash = "sha256-yxuK4IvU5jmDXRDZLMhN9ZNI473eE6UejDBjy3pbSjY=";
  };

  # Unpacked to reuse the menu entry and icon inside the AppImage, and to
  # take out the bundled Prisma engines (see prismaEngines below).
  contents = pkgs.appimageTools.extract { inherit pname version src; };

  anythingllm-desktop = pkgs.appimageTools.wrapType2 {
    inherit pname version src;

    extraInstallCommands = ''
      install -Dm444 ${contents}/${pname}.desktop -t $out/share/applications

      # The bundled entry launches the AppImage through its own AppRun; point
      # it at the wrapped binary instead. --ozone-platform-hint=auto lets
      # Electron pick Wayland when the session offers it and fall back to X11
      # otherwise — upstream's installer hardcodes the Wayland flags, and only
      # when it detects KDE.
      substituteInPlace $out/share/applications/${pname}.desktop \
        --replace-fail 'Exec=AppRun --no-sandbox' \
          'Exec=${pname} --no-sandbox --ozone-platform-hint=auto --enable-wayland-ime'

      # Upstream ships its only icon under a bogus hicolor/0x0 directory; it is
      # really 256x256, so install it where the icon cache will find it.
      install -Dm444 ${contents}/usr/share/icons/hicolor/0x0/apps/${pname}.png \
        $out/share/icons/hicolor/256x256/apps/${pname}.png
    '';

    meta = {
      description = "AnythingLLM desktop app - all-in-one AI application";
      homepage = "https://anythingllm.com";
      platforms = [ "x86_64-linux" ];
      mainProgram = pname;
    };
  };

  # Prisma asks for a "linux-nixos" engine that is never published, and the
  # app dies before its window opens. It skips the download when the file is
  # already there, so the AppImage's own Debian engines are put there instead.
  # This commit is fixed inside the app. Re-check it when `version` changes:
  #   strings <extracted>/resources/app.asar | grep -o 'all_commits/[a-f0-9]*'
  prismaEngineCommit = "61e140623197a131c2a6189271ffee05a7aa9a59";
  engineDir = ".config/anythingllm-desktop/storage/.prisma/engines/${prismaEngineCommit}";

  # Copied into their own small package, so only ~35MB stays installed
  # instead of the whole unpacked AppImage.
  prismaEngines = pkgs.runCommand "${pname}-prisma-engines-${version}" { } ''
    mkdir -p $out
    cp ${contents}/resources/backend/node_modules/@prisma/engines/libquery_engine-debian-openssl-3.0.x.so.node $out/
    cp ${contents}/resources/backend/node_modules/@prisma/engines/schema-engine-debian-openssl-3.0.x $out/
  '';
in
{
  options.programs.anythingllm = {
    package = lib.mkOption {
      type = lib.types.package;
      default = anythingllm-desktop;
      defaultText = lib.literalExpression "the AnythingLLM AppImage, wrapped to run on NixOS";
      description = "The AnythingLLM build; a host may set a copy that uses the DPI proxy.";
    };
  };

  config = {
    home.packages = [ cfg.package ];

    home.file."${engineDir}/libquery_engine-linux-nixos.so.node".source =
      "${prismaEngines}/libquery_engine-debian-openssl-3.0.x.so.node";

    home.file."${engineDir}/schema-engine-linux-nixos".source =
      "${prismaEngines}/schema-engine-debian-openssl-3.0.x";
  };
}
