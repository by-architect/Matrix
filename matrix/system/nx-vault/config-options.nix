# Evaluated from the checkout by matrix config with a dummy store and no
# private vault. Machine paths use placeholders in the editor.
{ hostName, module ? "", checkFile ? "", schemaFile ? "", system ? "", migrate ? "" }:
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
if migrate != "" then
  let
    file = ../../../hosts + "/${hostName}/default.nix";
    host = import file;
    args = builtins.mapAttrs (name: _:
      if name == "lib" then lib else if name == "hostName" then hostName
      else throw "host-dependent value") (builtins.functionArgs host);
    body = host args;
    # Ask Nix where a declared option was set. Never evaluate the value.
    # The caller only moves self-contained assignments from these lines.
    locate = source: schema: builtins.mapAttrs (key: child:
      let
        name = lib.removeSuffix "-vault" key;
        pos = builtins.unsafeGetAttrPos name source;
      in if builtins.isList child then
        if pos != null && pos.file == toString file then pos.line else null
      else let group = builtins.tryEval (source.${key} or { });
           in locate (if group.success && builtins.isAttrs group.value then group.value else { }) child
    ) schema;
    home = body.home-manager.users.example or { };
    options = path:
      let source = if catalog.${path} != "home" || machine.system == "nix" then body
                   else if builtins.isFunction home then home { config = { }; } else home;
      in locate source (registry.schema path);
  in lib.genAttrs (builtins.fromJSON migrate) options
else if schemaFile != "" then
  lib.genAttrs (builtins.fromJSON (builtins.readFile schemaFile)) (path:
    if catalog ? ${path} then registry.schema path else throw "unknown module")
else if checkFile != "" then
  let
    edited = builtins.fromJSON (builtins.readFile checkFile);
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
}
