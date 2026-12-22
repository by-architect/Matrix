# sudo-rules — lets the main user run chosen commands with sudo, no password.
#
# How it works:
#   1. `sets` holds named sets of commands. They are private (they say
#      exactly what can run as root without a password), so a host reads them
#      from the vault: services.sudo.sets = vault.json "matrix-system-sudo-rules" "sets";
#      (the item matrix-system-sudo-rules, its field sets: the sets as JSON, stored with
#      nx-vault set matrix-system-sudo-rules sets).
#   2. A host lists the sets it wants in `rules`. A set name that does not
#      exist stops the build. Naming no sets adds no rules.
#
# Use it:      import it in a host: imports = [ …/modules/system/rules/sudo-rules.nix ];
# Settings:    user (the main user), sets (from the vault) and rules, in the host file
{ config, lib, ... }:
let
  cfg = config.services.sudo;

  available = cfg.sets;

  known = builtins.attrNames available;
  unknown = builtins.filter (name: !(builtins.elem name known)) cfg.rules;

  # Concatenated, then deduplicated: two sets may legitimately name the same
  # command, and sudoers should not list it twice.
  commands = lib.unique (lib.concatMap (name: available.${name} or [ ]) cfg.rules);
in
{
  options.services.sudo.user = lib.mkOption {
    type = lib.types.str;
    description = "The main user, who may run the chosen commands with no password. Set it in the host file.";
  };

  options.services.sudo.sets = lib.mkOption {
    type = lib.types.attrsOf (lib.types.listOf lib.types.str);
    default = { };
    example = lib.literalExpression ''{ nix = [ "/run/current-system/sw/bin/nixos-rebuild" ]; }'';
    description = ''
      Named sets of commands that `rules` can pick, each a list of commands.

      Private: they say what runs as root without a password. A host reads
      them from the vault: vault.json "matrix-system-sudo-rules" "sets".
    '';
  };

  options.services.sudo.rules = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    example = [ "nix" ];
    description = ''
      Names of the sets (from `sets`) that need no sudo password.

      The main user may run every command in these sets with sudo and no
      password. An empty list allows nothing.
    '';
  };

  config = {
    # Named sets are only useful if a typo is an error rather than silence.
    # Without this, misspelling a set name would quietly grant nothing and
    # look identical to the rule simply not applying.
    assertions = [{
      assertion = unknown == [ ];
      message =
        "services.sudo.rules names ${lib.concatStringsSep ", " unknown}, "
        + (if known == [ ]
           then "but services.sudo.sets is empty (the host reads it from the vault: vault.json \"matrix-system-sudo-rules\" \"sets\")."
           else "but the only sets defined are ${lib.concatStringsSep ", " known}.");
    }];

    # optional, not a bare list: a host with nothing to declare should add no
    # rule at all rather than an empty one, which sudo renders as a stanza
    # granting the user nothing and only makes sudoers harder to read.
    security.sudo.extraRules = lib.optional (commands != [ ]) {
      users = [ cfg.user ];
      commands = map
        (command: { inherit command; options = [ "NOPASSWD" ]; })
        commands;
    };
  };

  # Do not declare arp-scan's setuid wrapper here too: security-manager
  # (matrix/system/security-manager) already does. Two copies merge
  # into a broken capabilities string and break suid-sgid-wrappers.service.
}
