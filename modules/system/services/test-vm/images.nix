# Reuse NixOS's own store registration and image tools, once per closure.
{ pkgs, lib, cfg }:
let
  image = profile:
    let
      graphical = builtins.elem profile [ "desktop" "hyprland" "niri" ];
      guest = (import (pkgs.path + "/nixos/lib/eval-config.nix") {
        system = pkgs.stdenv.hostPlatform.system;
        modules = [
          ./guest.nix
          (import ./profile.nix profile)
          {
            virtualisation = {
              inherit (cfg) memorySize cores diskSize;
              graphics = graphical;
              qemu.virtioKeyboard = graphical;
              qemu.options = if graphical then [
                "-display none" "-vga virtio" "-serial stdio" "-monitor none"
              ] else [ "-vga none" ];
            };
          }
        ];
      }).config;
      inherit (import (pkgs.path + "/nixos/lib/store-registration-info.nix") {
        hostPkgs = pkgs;
        rootPaths = guest.virtualisation.additionalPaths;
      }) regInfo regInfoPath;
      paths = pkgs.closureInfo { rootPaths = [ guest.system.build.toplevel regInfo ]; };
      prepare = pkgs.writeShellScript "matrix-test-store-${profile}" ''
        set -euo pipefail
        ${import (pkgs.path + "/nixos/lib/erofs-store-image.nix") {
          hostPkgs = pkgs;
          storePaths = "${paths}/store-paths";
          label = "nix-store";
          destination = ''"$1"'';
        }}
      '';
    in {
      inherit graphical regInfoPath;
      prepare = toString prepare;
      sizeFile = "${paths}/total-nar-size";
      version = baseNameOf guest.system.build.toplevel;
      runner = lib.getExe guest.system.build.vm;
    };
in lib.genAttrs [ "minimal" "server" "desktop" "hyprland" "niri" ] image
