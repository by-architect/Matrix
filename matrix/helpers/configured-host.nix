# Apply one host's vault settings at the same boundary as default.nix. Keep
# imports independent of the module system's config fixed point.
{ lib, hostName, system, root ? ../.., vault ? import ./vault.nix { optional = true; } }:
let
  file = root + "/hosts/${hostName}/default.nix";
  settings = vault.hostSettings hostName;
  machine = settings.machine or { };
  applyMachine = import ./machine-settings.nix { inherit vault hostName; };
  extra = if settings ? hostNix then vault.hostImports hostName else [ ];
  modules = settings.modules or { };
  registry = import ./config-modules.nix { inherit lib root hostName system; };
  kind = path: registry.catalog.${path} or (throw "matrix config: unknown module on ${hostName}");
  paths = builtins.attrNames modules;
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
  base = if modules == { } && machine == { } then file
    else if system == "nix" && systems != [ ] then throw "matrix config: expected Home Manager modules"
    else wrap (if system == "nix" then configure homes else host) (import file);
in
if extra == [ ] then base else { imports = [ base ] ++ extra; }
