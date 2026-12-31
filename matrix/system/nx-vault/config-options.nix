# Evaluated from the checkout by matrix config with a dummy store and no
# private vault. Only option defaults and public module names leave Nix.
{ hostName, module ? "", checkFile ? "", schemaFile ? "" }:
let
  lib = import <nixpkgs/lib>;
  machine = (import ../../helpers/machines.nix { }).${hostName};
  registry = import ../../helpers/config-modules.nix { inherit lib hostName; inherit (machine) system; };
  inherit (registry) catalog;
  # Validate edited values using the same option tree as the build, without
  # looking up any key material. Python checks the references in the live vault.
  check = path: spec: if !(catalog ? ${path}) then throw "unknown module" else
    registry.configure (_: ref: ref) path (spec // { enabled = true; }) { };
in
if schemaFile != "" then
  lib.genAttrs (builtins.fromJSON (builtins.readFile schemaFile)) (path:
    if catalog ? ${path} then registry.schema path else throw "unknown module")
else if checkFile != "" then
  builtins.deepSeq (lib.mapAttrs check (builtins.fromJSON (builtins.readFile checkFile))) true
else if module != "" then
  if catalog ? ${module} then registry.defaults module else throw "unknown module"
else {
  paths = builtins.attrNames catalog;
  machine = { inherit (machine) access batteryExist consumableNetwork sudoReaders; };
}
