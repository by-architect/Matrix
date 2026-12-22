# git — git, with your name and email and a few safe defaults.
#
# How it works:
#   1. Installs git, delta (easier-to-read diffs) and gh (GitHub's command line).
#   2. Your name and email are the host file's: programs.git.settings.user.name
#      and .email (from the vault, so no address is written in the repo).
#   3. GitHub and GitLab addresses that start with https:// use SSH instead.
#   4. Push and pull also take care of a repo's submodules.
#   5. Signed tags and commits (git tag -s, git commit -S) use the main SSH
#      key, so no gpg is needed; git tag -v checks them against its public
#      half (allowedSigningKey).
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/modules/home-manager/apps/git ];
#              with the main key's public half: programs.git.allowedSigningKey = vault."matrix-ssh-main".pub;
# Settings:    programs.git.settings.user.name and .email, and allowedSigningKey, in the host file
{ lib, config, pkgs, hostName, ... }:

let
  # A key from the vault, one text or a list of lines, as text ending in one newline.
  asText = value:
    if builtins.isList value then lib.concatStringsSep "\n" value + "\n"
    else if lib.hasSuffix "\n" value then value
    else value + "\n";
  mainPub = lib.trim (asText config.programs.git.allowedSigningKey);

  # Whose signatures git tag -v / git log --show-signature trust: your
  # email with the main key.
  allowedSigners = pkgs.writeText "git-allowed-signers"
    "${config.programs.git.settings.user.email} namespaces=\"git\" ${mainPub}\n";
in
{
  options.programs.git.allowedSigningKey = lib.mkOption {
    type = lib.types.either lib.types.str (lib.types.listOf lib.types.str);
    description = "The main SSH key's public half, whose signatures git trusts under your email. Set it in the host file from the vault.";
  };

  config = {
    home.packages = with pkgs; [
      git
      delta
      gh
    ];

    programs.git = {
      enable = true;
      settings = {
        init.defaultBranch = "main";
        # Use SSH even for remotes cloned by https:// address. The SSH key
        # is matrix-ssh-main in the vault.
        url."ssh://git@github.com/".insteadOf = "https://github.com/";
        url."ssh://git@gitlab.com/".insteadOf = "https://gitlab.com/";

        # Refuse to push while a submodule commit is not pushed
        # yet. Otherwise other machines fail to pull with "reference is not
        # a tree".
        push.recurseSubmodules = "check";

        # Pull updates submodules too, so they never go stale.
        submodule.recurse = true;

        # Sign with the SSH key (~/.ssh/id_rsa, from the ssh module) instead
        # of gpg, which is not installed: release scripts tag with git tag -s.
        gpg.format = "ssh";
        user.signingKey = "${config.home.homeDirectory}/.ssh/id_rsa.pub";
        gpg.ssh.allowedSignersFile = "${allowedSigners}";
      };
    };

    programs.delta = {
      enable = true;
      enableGitIntegration = true;
    };
  };
}
