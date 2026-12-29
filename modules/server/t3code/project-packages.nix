# The ordinary and customised images use the same recipe. In particular, a
# removed package must not survive in a lower Docker layer or a /bin link.
{ pkgs, base, defaultPackages, docker ? null }:
let
  loadImage = import ../openshell/load-image.nix { inherit pkgs docker; };
  tools = pkgs.buildEnv {
    name = "project-tools";
    paths = pkgs.lib.flatten (builtins.attrValues defaultPackages);
    pathsToLink = [ "/bin" ];
  };
  # Only the owner's pinned paths and recipe are passed to nix-build.
  # Store paths are data here, so a project cannot supply Nix code.
  manifest = pkgs.writeText "project-packages.json" (builtins.toJSON {
    inherit (base) contents config fakeRootCommands;
    setup = pkgs.writeText "project-image-setup.sh" base.extraCommands;
    # Preserve every installed output (including Vim's separate xxd) and
    # nixpkgs' command priorities (procps and util-linux both have kill).
    packages = builtins.listToAttrs (pkgs.lib.zipListsWith pkgs.lib.nameValuePair
      (builtins.attrNames defaultPackages) tools.chosenOutputs);
  });
  expression = pkgs.writeText "project-tools.nix" ''
    { names, tag }:
    let
      pkgs = import ${pkgs.path} { system = "${pkgs.stdenv.hostPlatform.system}"; };
      # fromJSON needs plain text. Re-attach only the selected store paths
      # below, so removed tools are not dependencies of the resulting image.
      spec = builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.readFile ${manifest}));
      changes = builtins.fromJSON names;
      removed = map (pkgs.lib.removePrefix "-") (builtins.filter (pkgs.lib.hasPrefix "-") changes);
      extras = builtins.filter (name: !(pkgs.lib.hasPrefix "-" name)) changes;
      package = name:
        let value = pkgs.lib.attrByPath (pkgs.lib.splitString "." name) null pkgs;
        in if pkgs.lib.isDerivation value then value else throw ("Unknown package " + name);
      defaults = builtins.mapAttrs (_: pkg: map (path: {
        outPath = builtins.storePath path;
        meta.priority = pkg.priority;
      }) pkg.paths) spec.packages;
      image = (import ${./project-packages.nix} {
        inherit pkgs;
        defaultPackages = pkgs.lib.genAttrs extras package // builtins.removeAttrs defaults removed;
        base = {
          name = "localhost/matrix-project-tools";
          inherit tag;
          inherit (spec) config fakeRootCommands;
          contents = map builtins.storePath spec.contents;
          extraCommands = "source " + builtins.storePath spec.setup;
        };
      }).image;
      loader = import ${../openshell/load-image.nix} { inherit pkgs; };
    in pkgs.linkFarm "project-image" {
      stream = image;
      size = loader.size image;
    }
  '';
in {
  image = pkgs.dockerTools.streamLayeredImage (base // { contents = base.contents ++ [ tools ]; });
  # Called under pmc limited on the owning host, before saving the change.
  builder = pkgs.writeShellApplication {
    name = "matrix-project-packages";
    runtimeInputs = [ pkgs.nix pkgs.coreutils docker ];
    text = ''
      work=$(mktemp -d)
      trap 'rm -rf "$work"' EXIT
      nix-build --no-build-output ${expression} --argstr tag "$1" --argstr names "$2" -o "$work/image"
      ${loadImage.command} "localhost/matrix-project-tools:$1" --stream "$work/image/stream" --size "$work/image/size"
    '';
  };
}
