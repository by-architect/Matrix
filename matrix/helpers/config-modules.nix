# The editor and the build use the same import paths and option declarations.
# Nothing from the vault is ever interpreted as Nix or as a filesystem path.
{ lib, hostName, system ? null, root ? ../.. }:
let
  home = path: lib.any (prefix: lib.hasPrefix prefix path)
    [ "modules/home-manager/" "profiles/home/" "matrix/home/" ];
  android = lib.hasPrefix "modules/android/";
  entry = path: if lib.hasSuffix ".nix" path then path else "${path}/default.nix";
  # A module directory owns its helpers. Separately importable children
  # advertise an import in the header, as in scripts/template/render.py.
  # Standalone modules (including Android repos) can also be bare functions
  # taking the usual module arguments. Exclude helpers requiring other inputs.
  standalone = file:
    let
      module = import file;
      args = builtins.functionArgs module;
    in if !builtins.isFunction module then builtins.isAttrs module
       else lib.all (name: args.${name} || builtins.elem name
         [ "lib" "config" "options" "pkgs" "pkgs-unstable" "hostName" "inputs" "system" ])
         (builtins.attrNames args);
  scan = nested: dir:
    let
      files = builtins.readDir (root + "/${dir}");
      visit = name:
        let
          path = "${dir}/${name}";
          target = if name == "default.nix" then dir else path;
          header = builtins.match ".*\n# Use it:[^\n]*imports = [[] [^ ]+ ][^\n]*\n.*"
            ("\n" + builtins.readFile (root + "/${path}")) != null;
        in
        if files.${name} == "directory" then scan (nested || files ? "default.nix") path
        else if files.${name} != "regular" || !lib.hasSuffix ".nix" name || name == "TEMPLATE.nix"
          || path == "matrix/system/machine.nix" then [ ]
        else if (!nested && name == "default.nix") || header ||
          (!nested && !(files ? "default.nix") && standalone (root + "/${path}")) then [ target ]
        else [ ];
    in builtins.concatMap visit (builtins.attrNames files);
  paths = builtins.concatMap (scan false) [
    "modules/server" "modules/system" "modules/home-manager" "modules/android"
    "matrix/system" "matrix/home" "profiles/home"
  ];
  # On Android the shared Syncthing module runs directly under Nixup.
  kind = path:
    if android path || (system == "android" && path == "matrix/home/syncthing") then "android"
    else if home path then "home" else "system";
  allowed = path: scope:
    if system == null then true
    else if system == "nix" then scope == "home"
    else if system == "android" then scope != "system" || lib.hasPrefix "matrix/system/" path
    else scope != "android";
  catalog = lib.filterAttrs allowed (lib.genAttrs paths kind);

  # Read declarations without evaluating an entire host, requiring its hardware
  # file, or forcing any of its config, packages or private inputs. Follow
  # helpers imported inside the module directory, stopping at other modules.
  declarations = path:
    let
      file = root + "/${entry path}";
      local = child: builtins.isPath child && lib.hasPrefix "${toString root}/${path}/" (toString child)
        && !(catalog ? ${lib.removeSuffix "/default.nix" (lib.removePrefix "${toString root}/" (toString child))});
      read = source:
        let
          module = import source;
          param = name:
            if name == "lib" then lib
            else if name == "hostName" then hostName
            else throw "matrix config: host-dependent option";
          body = if builtins.isFunction module
            then module (builtins.mapAttrs (name: _: param name) (builtins.functionArgs module))
            else module;
          children = builtins.filter local (body.imports or [ ]);
          checked = builtins.tryEval (builtins.deepSeq children children);
        in lib.foldl' lib.recursiveUpdate (body.options or { })
          (map read (if checked.success then checked.value else [ ]));
      # A fixed submodule has its own declared fields. Lists and attrsOf
      # remain single options because the user chooses their entries.
      expand = tree: builtins.mapAttrs (_: opt:
        if !lib.isOption opt then expand opt
        else if editable opt && (opt.type.name or "") == "submodule"
        then expand (builtins.removeAttrs (opt.type.getSubOptions [ ]) [ "_module" ])
        else opt
      ) tree;
    in expand (read file);
  editable = option: !(option.readOnly or false || option.internal or false);
  # Mark credentials in the JSON without changing portable modules' Nix APIs.
  secret = name: builtins.match ".*(password|passwd|passphrase|token|secret|key|salt)|pass|psk|arl"
    (lib.toLower name) != null;
  field = name: if secret name then "${name}-vault" else name;

  # Do not stringify derivations, functions, paths, or values that require
  # the rest of the host. Null leaves the Nix value in charge at build time.
  plain = value:
    if builtins.isList value then map plain value
    else if builtins.isPath value || builtins.isFunction value || lib.isDerivation value
      || (builtins.isString value && builtins.hasContext value) then throw "not a JSON default"
    else if builtins.isAttrs value then lib.mapAttrs' (name: v: lib.nameValuePair (field name)
      (if secret name then null else plain v)) value
    else value;
  defaultsOf = leaf: tree: lib.mapAttrs' (name: opt:
    let
      value = plain (opt.default or null);
      result = builtins.tryEval (builtins.deepSeq value value);
    in if !lib.isOption opt then lib.nameValuePair name (defaultsOf leaf opt)
       else lib.nameValuePair (field name)
         (leaf name opt (if secret name || lib.hasSuffix "-vault" name || !result.success then null else result.value))
  ) (lib.filterAttrs (_: opt: !lib.isOption opt || editable opt) tree);

  # Only the editor needs the public documentation for computed defaults.
  # Do not force a host configuration or a secret to explain a placeholder.
  editorLeaf = name: opt: value:
    let
      doc = if value == { } then opt.description or "" else opt.defaultText or "";
      text = if builtins.isAttrs doc then doc.text or "" else doc;
      hint = builtins.tryEval (if builtins.isString text && !(builtins.hasContext text) then text else "");
    in [ value ] ++ lib.optional (!secret name && hint.success && hint.value != "") hint.value;

  # Also translate references inside lists and free-form settings, for example
  # the pass-vault field of an rclone section.
  nested = resolve: labels: value:
    if builtins.isList value then map (nested resolve labels) value
    else if !builtins.isAttrs value then value
    else if value ? _type then throw "matrix config: Nix merge directives are not allowed"
    else lib.mapAttrs' (name: v:
      let target = lib.removeSuffix "-vault" name;
      in if name != target then
        if value ? ${target} then throw "matrix config: conflicting vault fields"
        else lib.nameValuePair target (if v == null then null else resolve target v)
      else if !labels && secret name then throw "matrix config: use a -vault reference for credentials"
      else lib.nameValuePair name (nested resolve labels v)
    ) value;

  # Walk only declared options. A JSON object cannot supply imports, module
  # arguments, a second module's options, or a Nix merge directive.
  change = resolve: enabled: tree: values: base:
    let
      names = if enabled then builtins.attrNames values else builtins.attrNames tree;
      apply = acc: key:
        let
          name = if tree ? ${key} then key else lib.removeSuffix "-vault" key;
          opt = tree.${name} or (throw "matrix config: unknown option");
          value = values.${key} or null;
          ref = lib.hasSuffix "-vault" key;
          # Group and feed names are user labels, e.g. "Turkey" ends in
          # "key". Keep credential checks on ordinary option records.
          labels = name == "feedGroups" && opt.type.name == "attrsOf"
            && (opt.type.nestedTypes.elemType.name or "") == "attrsOf"
            && (opt.type.nestedTypes.elemType.nestedTypes.elemType.name or "") == "str";
          result = if ref then resolve name value else nested resolve labels value;
          group = change resolve enabled opt value (acc.${name} or { });
        in
        if !lib.isOption opt then
          if enabled && (!builtins.isAttrs value || key != name) then throw "matrix config: expected an option group"
          else if !enabled && !(acc ? ${name}) then acc
          else if !enabled && group == { } then builtins.removeAttrs acc [ name ]
          else acc // { ${name} = group; }
        else if !enabled then builtins.removeAttrs acc [ name ]
        else if !editable opt || key != field name then throw "matrix config: option cannot be set this way"
        else if value == null then acc
        else if (!ref || key == name) && !(opt.type.check result) then throw "matrix config: wrong option type"
        else acc // { ${name} = result; };
    in lib.foldl' apply base names;
in
{
  inherit catalog;
  defaults = path: defaultsOf (_: _: lib.id) (declarations path);
  schema = path: defaultsOf (_: _: lib.singleton) (declarations path);
  editorSchema = path: defaultsOf editorLeaf (declarations path);
  configure = resolve: path: spec: base:
    change resolve spec.enabled (declarations path) spec.options base;
}
