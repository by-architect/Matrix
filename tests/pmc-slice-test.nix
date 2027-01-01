# Render the build slice with the same Home Manager and sd-switch as the host.
# pmc limited nix build --impure --no-link --file tests/pmc-slice-test.nix
let
  inputs = (builtins.getFlake (toString ../.)).inputs;
  pkgs = inputs.nixpkgs.legacyPackages.${builtins.currentSystem};
  home = inputs.home-manager.lib.homeManagerConfiguration {
    inherit pkgs;
    extraSpecialArgs.osConfig = { };
    modules = [
      ../matrix/home/project-manager
      {
        home.username = "sample";
        home.homeDirectory = "/home/sample";
        home.stateVersion = "26.05";
        home.packages = pkgs.lib.mkForce [ ];
        services.project-manager.pmc = {
          enable = true;
          buildMemory = "30%";
        };
      }
    ];
  };
  slice = home.config.systemd.user.slices.pmc;
in
assert slice.Unit.X-SwitchMethod == "keep-old";
assert slice.Slice.MemoryHigh == "30%";
assert slice.Slice.MemorySwapMax == "4G";
pkgs.linkFarm "pmc-switch-test" {
  "pmc.slice" = home.config.xdg.configFile."systemd/user/pmc.slice".source;
  "sd-switch" = pkgs.lib.getExe pkgs.sd-switch;
}
