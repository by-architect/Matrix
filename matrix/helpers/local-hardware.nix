# Only NixOS reads the target machine's own hardware, during impure evaluation.
# scripts/eval-hosts.sh supplies stand-in disks for other machines.
{ inputs, lib, ... }@args:
let
  directory = args.matrixHardwareDirectory or /etc/nixos;
  generated = directory + "/hardware-configuration.nix";
  disk = directory + "/disk.nix";
  hibernation = directory + "/hibernation.nix";
  hasGenerated = builtins.pathExists generated;
  hasDisk = builtins.pathExists disk;
in
{
  imports =
    if directory == null then [ ]
    else if !hasGenerated && !hasDisk then
      throw "Matrix needs ${toString generated} or ${toString disk} on the target machine. Check the local hardware files and use --impure."
    else
      lib.optional hasGenerated (import ./hardware-configuration.nix generated)
      ++ lib.optionals hasDisk [ inputs.disko.nixosModules.disko disk ]
      ++ lib.optional (builtins.pathExists hibernation) hibernation;
}
