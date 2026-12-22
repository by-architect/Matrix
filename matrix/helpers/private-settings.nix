# Shared selectors point at existing logins. Passwords and keys stay in those items.
{ vault ? import ./vault.nix { } }:
let
  read = name:
    if vault.items ? ${name} && vault.items.${name} ? settings
    then vault.json name "settings"
    else throw "Missing ${name}.settings. Run setup-vault-private.sh on your signed-in machine, then pull the vault.";
  accounts = read "matrix-system-accounts";
  services = read "matrix-system-services";
  lookup = selector:
    vault.items.${accounts.${selector}} or
      (throw "Check ${selector} in matrix-system-accounts. The selected login is missing.");
in {
  inherit accounts services;
  gitUser = { name = (lookup "gitItem").user; email = (lookup "gitMailItem").mail; };
  github = lookup "gitItem";
  play = lookup "playItem";
  primary = lookup "primaryItem";
  secondary = lookup "secondaryItem";
  cardRoot =
    if builtins.match "[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}" services.card != null
    then "/storage/${services.card}"
    else throw "Check the SD card identifier in matrix-system-services.";
}
