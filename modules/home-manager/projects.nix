# projects — where this user's git projects live, for every tool that
# looks for them.
#
# How it works:
#   1. One setting, home.projectsDirectory: the folder that holds the
#      projects, as <project>/branches/<branch>. ~/Projects by default.
#   2. pm, the tmux project keys and the shell read it, so a machine that
#      keeps its projects elsewhere (mjolnir: ~/Storage/Projects) sets it
#      once, in the host's home-manager.users.<user>.
#   3. The modules that need it import this file themselves; nothing to
#      import by hand.
#
# Change it:   home.projectsDirectory = "/home/<user>/Storage/Projects";
{ config, lib, ... }:
{
  options.home.projectsDirectory = lib.mkOption {
    type = lib.types.str;
    default = "${config.home.homeDirectory}/Projects";
    defaultText = lib.literalExpression ''"''${config.home.homeDirectory}/Projects"'';
    description = ''
      Folder that holds the git projects, as <project>/branches/<branch>.

      pm, pmc, the tmux project keys, the agent tools and the shell all look
      here.
    '';
  };
}
