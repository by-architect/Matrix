# Use the same Nix renderer for standalone defaults and runtime templates.
let
  dark = builtins.fromJSON (builtins.readFile ./profiles/dark.json);
  tokens = section: builtins.mapAttrs (name: _: "@${section}.${name}@") dark.${section};
in
{
  inherit dark;
  ui = tokens "ui";
  ansi = tokens "ansi";
  terminalColors = p: with p.ansi; [
    black red green yellow blue magenta cyan white
    brightBlack brightRed brightGreen brightYellow brightBlue brightMagenta brightCyan brightWhite
  ];
}
