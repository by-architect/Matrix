# dump-options — every option this repo's modules declare, as JSON.
#
# How it works:
#   1. gen-template.sh lists the modules first (render.py scan): every file
#      whose header has a "Use it:" line, whether it is a system or a
#      home-manager module, and the option paths its files declare.
#   2. This loads one host from the flake with every system module added, and
#      its main user with every home-manager module added, so every option
#      exists at once.
#   3. Walks those option paths and keeps the options declared in this repo
#      (NixOS and home-manager have options of the same names: services.
#      nextcloud, programs.vdirsyncer, … — theirs are left out). For each:
#      path, type, default, description and the files that declare it, and
#      inside list/attrs options such as sync pairs, the fields of each entry.
#   4. render.py turns that into the TEMPLATE.nix files.
#
# Run it through scripts/gen-template.sh, not by hand.
{ flake, host, modulesFile }:

let
  f = builtins.getFlake flake;
  lib = f.inputs.nixpkgs.lib;
  src = toString f.outPath;
  modules = builtins.fromJSON (builtins.readFile modulesFile);

  importable = kind: map (m: "${src}/${m.path}")
    (lib.filter (m: m.kind == kind && (lib.hasPrefix "modules/" m.path || lib.hasPrefix "matrix/" m.path)) modules);
  user = (import "${src}/matrix/helpers/network-helper.nix" { }).hosts.${host}.user;
  c = f.nixosConfigurations.${host}.extendModules {
    # Local disks and hibernation are outside the reusable module catalog.
    specialArgs.matrixHardwareDirectory = null;
    modules = importable "nixos" ++ [ { home-manager.users.${user}.imports = importable "hm"; } ];
  };
  hmOptions = c.options.home-manager.users.valueMeta.attrs.${user}.configuration.options;

  isOption = v: builtins.isAttrs v && (v._type or "") == "option";

  # A value as Nix source, short. Packages print as pkgs.<name>.
  render = depth: v:
    if lib.isDerivation v then "pkgs.${v.pname or (lib.getName v)}"
    else if builtins.isString v then builtins.toJSON v
    else if builtins.isBool v then (if v then "true" else "false")
    else if builtins.isInt v || builtins.isFloat v then toString v
    else if v == null then "null"
    else if builtins.isPath v then toString v
    else if builtins.isList v then
      (if v == [ ] then "[ ]"
       else if depth > 1 || builtins.length v > 8 then "[ … ]"
       else "[ " + lib.concatMapStringsSep " " (render (depth + 1)) v + " ]")
    else if builtins.isAttrs v then
      (if v == { } then "{ }"
       else if depth > 1 || builtins.length (builtins.attrNames v) > 4 then "{ … }"
       else "{ " + lib.concatStrings (lib.mapAttrsToList (k: x: "${k} = ${render (depth + 1) x}; ") v) + "}")
    else if builtins.isFunction v then "<function>"
    else "…";

  textOf = t: if builtins.isAttrs t then t.text or "" else toString t;

  defaultOf = o:
    if o ? defaultText then textOf o.defaultText
    else if !(o ? default) then null
    else
      let r = builtins.tryEval (render 0 o.default);
      in if r.success then r.value else "…";

  describe = o: textOf (o.description or "");

  # The files that declare an option, relative to the repo ("modules/…").
  declsOf = o: map (d: lib.removePrefix "${src}/" (toString d)) (o.declarations or [ ]);
  ours = o: lib.any (d: lib.hasPrefix "modules/" d || lib.hasPrefix "matrix/" d) (declsOf o);

  # The fields of each entry, for list and attrs options of submodules.
  subOptions = depth: o:
    if depth > 2 then [ ]
    else
      let r = builtins.tryEval (o.type.getSubOptions [ ]);
      in if r.success && builtins.isAttrs r.value then walk (depth + 1) "" r.value else [ ];

  entry = depth: path: o: {
    inherit path;
    type = o.type.description or "";
    default = defaultOf o;
    desc = describe o;
    decls = declsOf o;
    internal = o.internal or false;
    readOnly = o.readOnly or false;
    visible = o.visible or true;
    sub = subOptions depth o;
  };

  # Below the top (depth 0) only this repo's options are kept; inside an entry
  # (depth > 0) every field belongs to the option it came from.
  walk = depth: prefix: tree:
    if isOption tree then (if depth > 0 || ours tree then [ (entry depth prefix tree) ] else [ ])
    else if builtins.isAttrs tree then
      builtins.concatMap
        (k:
          let r = builtins.tryEval tree.${k};
          in if r.success && k != "_module"
            then walk depth (if prefix == "" then k else "${prefix}.${k}") r.value
            else [ ])
        (builtins.filter (k: builtins.substring 0 1 k != "_") (builtins.attrNames tree))
    else [ ];

  walkAll = tree: prefixes: lib.unique (builtins.concatMap
    (p: walk 0 p (lib.attrByPath (lib.splitString "." p) { } tree))
    prefixes);
  prefixesOf = kind: lib.unique (builtins.concatMap (m: m.prefixes) (lib.filter (m: m.kind == kind) modules));
in
{
  inherit host user;
  home = (import "${src}/matrix/helpers/network-helper.nix" { }).hosts.${host}.home;
  nixos = walkAll c.options (prefixesOf "nixos");
  hm = walkAll hmOptions (prefixesOf "hm");
}
