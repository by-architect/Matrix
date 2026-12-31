{ pkgs, lib, access }:
let
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
in
printer.mkApp {
  name = "matrix-test";
  description = "Reserve a NixOS environment for this shell. The default is headless.";
  usage = "matrix-test [--node 1|2] ACTION [--pick | PROFILE | ID | --env NAME] [ARGS...]";
  help = [
    {
      section = "Selecting a guest";
      items = [
        { action = "--pick"; desc = "Choose a target for any action, e.g. view --pick, run --pick id or stop --pick."; }
        { action = "start --agent NAME PROFILE"; desc = "Label this session for view NAME. IDs look like mjolnir-desktop-1."; }
        { action = "create NAME --pick"; desc = "Choose the profile for a new named environment."; }
      ];
    }
    {
      section = "Profiles: minimal, server, desktop, hyprland, niri, network";
      items = [
        { action = "list"; desc = "Show hosts, resources, disks, session IDs and agent names without booting guests."; }
        { action = "create NAME [PROFILE]"; desc = "Create a named disk and start it for this shell."; }
        { action = "start [PROFILE]"; desc = "Reserve a free instance on the best available host and wait for SSH."; }
        { action = "status [ID | NAME]"; desc = "Inspect a session across hosts. The default shows this shell's reservations."; }
        { action = "shell [PROFILE]"; desc = "Open a root terminal in /work. The default action is shell."; }
        { action = "sync [PROFILE]"; desc = "Replace /work with the checkout including non-ignored new files."; }
        { action = "run [PROFILE] COMMAND ..."; desc = "Run in /work. Use run -- COMMAND to escape a profile name."; }
        { action = "build [PROFILE] [ARGS...]"; desc = "Sync and build the Matrix guest system or pass arguments to nix build."; }
        { action = "logs [PROFILE] [build | OPTIONS...]"; desc = "Read the last build output or the guest journal."; }
        { action = "test visual|network|FILE"; desc = "Sync and run a NixOS test in minimal. Visual tests save a PNG."; }
      ];
    }
    {
      section = "A running desktop";
      items = [
        { action = "screenshot PROFILE [FILE]"; desc = "Save a PNG, default PROFILE.png."; }
        { action = "key PROFILE KEY..."; desc = "Press QEMU key codes together, e.g. ctrl alt t."; }
        { action = "click PROFILE X Y"; desc = "Left-click at screen percentages from 0 to 100."; }
        { action = "view ID | NAME | --pick"; desc = "Open a desktop quietly in the background by session ID, agent or disk name on any configured host."; }
        { action = "view --pick --log"; desc = "Keep the viewer in this terminal and show logs. Works with any view selector."; }
        { action = "share PROFILE"; desc = "Issue an optional private desktop ticket for view --ticket."; }
      ];
    }
    {
      section = "Persistent disks";
      items = [
        { action = "snapshot PROFILE LABEL"; desc = "Shut down cleanly, snapshot the disks and restart."; }
        { action = "restore PROFILE LABEL"; desc = "Replace current disk changes with the snapshot and restart."; }
        { action = "stop [PROFILE]"; desc = "Release one guest or all this shell's guests. Keep their disks."; }
        { action = "destroy HOST/NAME"; desc = "Delete a stopped environment and all its snapshots."; }
      ];
    }
  ];
  runtimeInputs = with pkgs; [ gitMinimal gnutar openssh socat python3 bash fzf ]
    ++ lib.optionals (access != "/sandbox/.matrix-test") [ pkgs.virt-viewer pkgs.systemd ];
  text = ''
    case "''${1:-}" in
      help) help_output; exit 0 ;;
      -h|--help) help_output "$@"; exit 0 ;;
    esac
    exec python3 -I ${./session.py} ${lib.escapeShellArg access} ${./client.sh} "$@"
  '';
}
