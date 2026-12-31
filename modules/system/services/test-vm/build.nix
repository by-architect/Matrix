# Build the chosen profile from a checkout without loading private host data.
{ profile ? "minimal" }:
(import <nixpkgs/nixos> {
  configuration = {
    imports = [ ./guest.nix (import ./profile.nix profile) ];
    virtualisation.graphics = builtins.elem profile [ "desktop" "hyprland" "niri" ];
  };
}).system
