# Convert a pulled host note to a module for NixOS, Nixup or Home Manager.
# Only older, partial configurations still need the checkout's host file.
{ lib, hostName, system, root ? ../.., vault ? import ./vault.nix { optional = true; } }:
let
  file = root + "/hosts/${hostName}/default.nix";
  settings = vault.hostSettings hostName;
  migrated = (settings.version or 1) == 2;
  machine = settings.machine or { };
  applyMachine = import ./machine-settings.nix { inherit vault hostName; };
  extra = if settings ? hostNix then vault.hostImports hostName else [ ];
  modules = settings.modules or { };
  registry = import ./config-modules.nix { inherit lib root hostName system; };
  kind = path: registry.catalog.${path} or (throw "matrix config: unknown module on ${hostName}");
  # Nix sorts attribute names. Preserve the original order of imported
  # modules (including list merges) from the private JSONC build copy.
  paths = if migrated then vault."host-${hostName}"._moduleOrder or (builtins.attrNames modules)
    else builtins.attrNames modules;
  homes = builtins.filter (path: kind path == "home") paths;
  systems = builtins.filter (path: kind path != "home") paths;

  # Preserve function arguments for NixOS, Nixup and Home Manager (including
  # a function inside home-manager.users). Most hosts need no wrapper at all.
  wrap = f: source: if lib.isFunction source then lib.mirrorFunctionArgs source (args: f (source args))
    else f source;
  configure = selected: original:
    let
      enabled = path: modules.${path}.enabled;
      source = path: root + "/${path}";
      matches = path: other: builtins.isPath other
        && (other == source path || other == source path + "/default.nix");
      imports = original.imports or [ ];
      keep = other: !lib.any (path: !enabled path && matches path other) selected;
      add = path: enabled path && !lib.any (matches path) imports;
      apply = body: path: registry.configure vault.configKey path modules.${path} body;
    in (lib.foldl' apply original selected) // {
      imports = builtins.filter keep imports ++ map source (builtins.filter add selected);
    };

  host = original:
    let
      body = configure systems original;
      user = vault."host-${hostName}".user;
      hm = body.home-manager or { };
      users = hm.users or { };
    in body
      // lib.optionalAttrs (machine != { }) {
        matrix = (body.matrix or { }) // { machine = applyMachine (body.matrix.machine or { }) machine; };
      }
      // lib.optionalAttrs (homes != [ ]) {
        home-manager = hm // { users = users // {
          ${user} = wrap (configure homes) (users.${user} or { });
        }; };
      };
  # main/host runs next to the in-memory cache. Give it the actual flake
  # root for helpers and assets, never a path from an editor's checkout.
  native = if !migrated then import file
    else if !(builtins.elem hostName vault.hostNames) || extra == [ ] then
      throw "matrix config: missing trusted main/host for ${hostName}"
    else import (builtins.head extra);
  source = if migrated && lib.isFunction native && lib.functionArgs native ? matrixRoot then
    lib.setFunctionArgs (args: native (args // { matrixRoot = root; }))
      (builtins.removeAttrs (lib.functionArgs native) [ "matrixRoot" ])
    else native;
  base = if !migrated && modules == { } && machine == { } then file
    else if system == "nix" && systems != [ ] then throw "matrix config: expected Home Manager modules"
    else wrap (if system == "nix" then configure homes else host) source;
in
if !(settings.enabled or true) then throw "matrix config: ${hostName} is disabled"
else if migrated || extra == [ ] then base else { imports = [ base ] ++ extra; }
