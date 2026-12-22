# The interactive shell has the same commands on both gateways. Only the
# projects folder and the sources of the two private connections vary.
{ pkgs, projects, mailSocketDir, tasksSocketDir }:
let
  shellClient = pkgs.writeTextFile {
    name = "matrix-shell-client";
    destination = "/bin/matrix";
    executable = true;
    text = "#!${pkgs.python3}/bin/python3 -I\n" + builtins.readFile ../../modules/server/agent-tools/shell_client.py;
  };
in
{
  name = "project-manager";
  packages = with pkgs; [ git gh glab codex shellClient ];
  skills = [ ../shell-skills/manage-inbox ];
  agentInstructions = ''
    Use the manage-inbox skill for Matrix mail and Nextcloud tasks.
    Start task lookups with `matrix tasks list`.
  '';
  environment = {
    GIT_OPTIONAL_LOCKS = "0";
    LANG = "C.UTF-8";
  };
  # Share each socket's directory so reconnects survive a new socket.
  paths = [
    { source = projects; target = "/sandbox/Projects"; readOnly = true; }
  ] ++ pkgs.lib.optional (mailSocketDir != null) {
    source = mailSocketDir; target = "/sandbox/.synapse"; readOnly = true;
  } ++ pkgs.lib.optional (tasksSocketDir != null) {
    source = tasksSocketDir; target = "/sandbox/.nextcloud"; readOnly = true;
  };
}
