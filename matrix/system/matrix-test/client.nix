{ pkgs, lib, access }:
let
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
in
printer.mkApp {
  name = "matrix-test";
  description = "Run builds as root in this machine's disposable NixOS guest.";
  usage = "matrix-test [shell | start | sync | run COMMAND ... | build [ARGS...] | logs [build | OPTIONS...] | stop]";
  help = [ {
    section = "The first connection starts the local VM";
    items = [
      { action = "start"; desc = "Wait up to five minutes for guest SSH and show the NixOS version."; }
      { action = "shell"; desc = "Open a root terminal in /work (default)."; }
      { action = "sync"; desc = "Replace /work with this Git checkout, including non-ignored new files."; }
      { action = "run COMMAND ..."; desc = "Run in /work without copying. Use bash -c for shell syntax."; }
      { action = "build"; desc = "Sync and build the test NixOS configuration from Matrix."; }
      { action = "build ARGS..."; desc = "Sync and run nix build -L --no-link with these arguments."; }
      { action = "logs [OPTIONS...]"; desc = "Read the guest journal, e.g. logs -u nix-daemon -n 50."; }
      { action = "logs build"; desc = "Show the last build's output."; }
      { action = "stop"; desc = "Power off and discard the guest, including builds, files and logs."; }
    ];
  } ];
  runtimeInputs = with pkgs; [ gitMinimal gnutar openssh socat ];
  text = ''
    access=${lib.escapeShellArg access}
  '' + builtins.readFile ./client.sh;
}
