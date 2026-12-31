# Both the flake's machine inventory and the evaluated host read these values.
# Only the three documented path prefixes are expanded. JSONC is never Nix.
{ vault, hostName }:
base: settings:
let
  home = name: "/home/${vault."host-${name}".user}";
  card = (import ./private-settings.nix { inherit vault; }).cardRoot;
  expand = value:
    let
      match = builtins.match "[$][{](home|homeOf:[a-zA-Z0-9_.-]+|cardRoot)[}](.*)" value;
      key = builtins.head match;
      prefix = if key == "home" then home hostName else if key == "cardRoot" then card
        else home (builtins.substring 7 (-1) key);
    in if builtins.isList value then map expand value
       else if builtins.isAttrs value then builtins.mapAttrs (_: expand) value
       else if builtins.isString value && match != null then prefix + builtins.elemAt match 1
       else value;
  overrides = expand settings;
  # Lists and the folder map are complete values. An empty value clears them.
  section = name: if overrides ? ${name} then {
    ${name} = (base.${name} or { }) // overrides.${name};
  } else { };
  given = base // overrides // section "sync" // section "logs";
  # Omit references only for this evaluation. Re-enabling a host restores
  # its links without rewriting any other host's saved settings.
  inherit (vault) hostEnabled;
  sync = given.sync or { };
  hotspot = sync.hotspotHost or null;
  keepPair = pair: builtins.all (side: !(side ? host) || hostEnabled side.host)
    [ pair.source pair.target ];
in
given
// (if builtins.isList (given.access or null) then { access = builtins.filter hostEnabled given.access; } else { })
// (if given ? sudoReaders then { sudoReaders = builtins.filter hostEnabled given.sudoReaders; } else { })
// (if given ? sync then {
  sync = sync
    // (if hotspot != null && !(hostEnabled hotspot) then { hotspotHost = null; } else { })
    // (if sync ? pairs then { pairs = builtins.filter keepPair sync.pairs; } else { });
} else { })
