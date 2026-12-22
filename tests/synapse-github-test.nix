# Render the bridge configuration with sample watches, without a vault,
# nixpkgs checkout, running Synapse or network access.
let
  letters = s: builtins.genList (i: builtins.substring i 1 s) (builtins.stringLength s);
  lib = builtins // {
    trim = s: s;
    splitString = delimiter: s: builtins.filter builtins.isString (builtins.split delimiter s);
    removeSuffix = suffix: s:
      let end = builtins.stringLength s - builtins.stringLength suffix;
      in if end >= 0 && builtins.substring end (-1) s == suffix then builtins.substring 0 end s else s;
    toLower = builtins.replaceStrings (letters "ABCDEFGHIJKLMNOPQRSTUVWXYZ") (letters "abcdefghijklmnopqrstuvwxyz");
    toInt = builtins.fromJSON;
    drop = n: xs: builtins.genList (i: builtins.elemAt xs (n + i)) (builtins.length xs - n);
    init = xs: builtins.genList (builtins.elemAt xs) (builtins.length xs - 1);
    last = xs: builtins.elemAt xs (builtins.length xs - 1);
    findFirst = f: fallback: xs: builtins.head ((builtins.filter f xs) ++ [ fallback ]);
    unique = builtins.foldl' (xs: x: if builtins.elem x xs then xs else xs ++ [ x ]) [ ];
    optional = cond: x: if cond then [ x ] else [ ];
    optionalString = cond: s: if cond then s else "";
    optionalAttrs = cond: attrs: if cond then attrs else { };
    nameValuePair = name: value: { inherit name value; };
  };
  pkgs = {
    python3.withPackages = _: "python";
    runCommand = _: _: _: "bridge";
    writeText = _: text: text;
  };
  defaults = {
    releases = true; tags = false; commits = false; issues = false; pulls = false;
    merges = false; comments = false; reviews = false; stars = false;
  };
  repo = name: (builtins.mapAttrs (_: _: null) defaults) // { repo = name; name = null; };
  render = issueCommentOwners:
    let
      config.services.synapse = {
        user = "test"; serverName = "test"; dataPath = "/unused"; port = 8008;
        bridges.github = {
          inherit defaults issueCommentOwners;
          repos = [
            ((repo "https://github.com/Example/App.git") // { issues = true; })
            (repo "example/Releases")
            (repo "Example-Other/App")
            ((repo "Example/Mixed") // { comments = true; })
          ];
          links = [ { url = "https://github.com/Team/Library/tags"; } ];
          follow = [ "https://github.com/example/app/issues/42" "https://github.com/example/unlisted/issues/9" ];
          gitlab = { projects = [ ]; host = "gitlab.com"; token = ""; };
          userPrefix = "github_"; login = "github"; owners = [ ]; password = ""; token = "";
          room = "GitHub"; avatars = false; userAgent = "test"; fetchTimeout = 1;
          initialItems = 1; intervalSeconds = 900;
        };
      };
      module = import ../modules/server/synapse/github.nix { inherit config lib pkgs; };
      command = module.config.systemd.services.matrix-server-synapse-github.serviceConfig.ExecStart;
    in builtins.fromJSON (lib.last (lib.splitString " --config " command));
in {
  owned = render [ "EXAMPLE" "team" "Unused" ];
  disabled = render [ ];
}
