{ writeShellApplication, python3, libnotify }:
writeShellApplication {
  name = "emergency-interrupt";
  runtimeInputs = [ libnotify ];
  text = ''
    exec ${python3}/bin/python3 -I ${./emergency-interrupt.py} "$@"
  '';
}
