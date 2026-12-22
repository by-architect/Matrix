# config-converter — turns lists from the secrets into config file text.
#
#   toConf [ { title, settings } … ]   each entry becomes a "[title]" section
#                                      of "key = value" lines (rclone.conf)
#   jsonToFile file "ssh.main.id_rsa"  each string becomes one line (key files)
#   asText value                       a key from the vault, given as one text or as a list of lines (as in the
#                                      vault), as text ending in one newline (key files want it)
{ lib, ... }:

let
  renderEntry = entry:
    "[${entry.title}]\n"
    + lib.concatStrings (lib.mapAttrsToList (key: value: "${key} = ${toString value}\n") entry.settings);

  # Resolve a dot-separated key path (e.g. "ssh.main.id_rsa") against a JSON value
  getByPath = data: jsonKey:
    lib.attrByPath (lib.splitString "." jsonKey) (throw "config-converter: key '${jsonKey}' not found") data;
in
{
  # entries: the sections, e.g. cloud-helper's remotes
  toConf = entries: lib.concatStringsSep "\n" (map renderEntry entries);

  # jsonPath: path to the JSON file (e.g. ../../../the vault)
  # jsonKey: the array-of-lines key inside that JSON (e.g. "ssh.main.id_rsa"), dot-separated for nested keys
  jsonToFile = jsonPath: jsonKey:
    let
      data = builtins.fromJSON (builtins.readFile jsonPath);
      lines = getByPath data jsonKey;
    in
    lib.concatStringsSep "\n" lines + "\n";

  # value: a key from the vault as one text, or as a list of lines (as in the vault); the text, ending in one
  # newline (key files want it)
  asText = value:
    if builtins.isList value then lib.concatStringsSep "\n" value + "\n"
    else if lib.hasSuffix "\n" value then value
    else value + "\n";
}
