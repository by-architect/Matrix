# Evaluated from the checkout by matrix config with a dummy store and no
# private vault. Machine paths use placeholders in the editor.
{ hostName, module ? "", system ? "", allDefaults ? false, editor ? false,
  # Installed editors from before the stdin change still pass file names.
  checkFile ? "", schemaFile ? "",
  checkJSON ? (if checkFile == "" then "" else builtins.readFile checkFile),
  schemaJSON ? (if schemaFile == "" then "" else builtins.readFile schemaFile) }:
let
  lib = import <nixpkgs/lib>;
  machine = if system != "" then (import ../../helpers/machines.nix { defaultsOnly = true; }) // { inherit system; }
    else (import ../../helpers/machines.nix { forEditor = true; }).${hostName};
  registry = import ../../helpers/config-modules.nix {
    inherit lib hostName;
    system = if system == "" then machine.system else system;
  };
  inherit (registry) catalog;
  # Validate edited values using the same option tree as the build, without
  # looking up any key material. Python checks the references in the live vault.
  check = path: spec: if !(catalog ? ${path}) then throw "unknown module" else
    registry.configure (_: ref: ref) path (spec // { enabled = true; }) { };
in
if schemaJSON != "" then
  lib.genAttrs (builtins.fromJSON schemaJSON) (path:
    if !(catalog ? ${path}) then throw "unknown module"
    else if editor then registry.editorSchema path else registry.schema path)
else if checkJSON != "" then
  let
    edited = builtins.fromJSON checkJSON;
    # Machine discovery reads plain data before Nix's module system runs.
    # Reject merge directives that would give those two readers different values.
    plain = value:
      if builtins.isList value then lib.all plain value
      else if builtins.isAttrs value then !(value ? _type) && lib.all plain (builtins.attrValues value)
      else true;
    checked = lib.evalModules {
      modules = [ ../machine.nix { matrix.machine = edited.machine; } ];
    };
  in assert plain edited.machine;
    builtins.deepSeq checked.config.matrix.machine
    (builtins.deepSeq (lib.mapAttrs check edited.modules) true)
else if module != "" then
  if catalog ? ${module} then registry.defaults module else throw "unknown module"
else {
  paths = builtins.attrNames catalog;
  inherit machine;
} // lib.optionalAttrs allDefaults {
  defaults = lib.mapAttrs (path: _: registry.defaults path) catalog;
}
