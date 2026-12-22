# sync-pause-helper — `matrix sync pause`: the file that says a machine takes
# part in no sync until `matrix sync resume`.
#
# How it works:
#   1. A machine is paused while this file is in its user's home:
#      ~/.local/state/matrix/sync-paused. `matrix sync pause` writes it (when,
#      and from which machine), `matrix sync resume` removes it. Being a file,
#      a pause lasts through rebuilds and restarts.
#   2. Every sync looks at it:
#        rsync pairs   skip a run while any machine the pair touches is paused
#                      (the other side is asked over SSH)
#        backups, git-sync, vdirsyncer   skip a run on a paused machine
#        Syncthing     stops on a computer, and its units do not start while
#                      the file is there; on the phone, whose units Seraph
#                      cannot stop, its guard pauses every device instead
{ }:

rec {
  # Under the user's home.
  file = ".local/state/matrix/sync-paused";

  # Shell: true while the machine whose user runs it is paused.
  check = ''[ -e "$HOME/${file}" ]'';

  # A plain command for another machine, over SSH: prints "paused" or nothing.
  probe = ''test -e "$HOME/${file}" && echo paused'';

  # A systemd user unit's condition: it starts only while not paused.
  unitCondition = "!%h/${file}";
}
