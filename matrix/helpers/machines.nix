# machines — every machine's matrix.machine (what it runs, its processor, its battery and its network, who it may
# reach, its Syncthing folders, its sync pairs and backups, its named logs), read from its vault settings,
# without building it.
#
# How it works:
#   1. A migrated host is complete in Vaultwarden. For older hosts only, default.nix is called with
#      stand-ins for its arguments (config, pkgs, lib, …) that stop with an error when used, and only its
#      matrix.machine is read. Nix reads lazily, so the rest of the file is never looked at.
#   2. So matrix.machine is written in plain values in the host file (matrix/system/machine.nix declares it,
#      with the same defaults as below): a value from config, pkgs, lib or another argument of the file stops
#      here and says which. A value of the file's own let works when it uses none of them (its home, from the
#      vault: the vault is read when that value is).
#   3. The flake picks how to build each machine from it (system, architecture), and the network helper
#      hands it to every module as net.hosts.<name>.machine and net.self.machine. The Matrix system reads
#      every machine's lists from it: Syncthing which machines list a folder's id, `matrix sync` every
#      machine's pairs and backups, `matrix log` where each machine keeps its logs.
#
# Use it:      machines = import …/matrix/helpers/machines.nix { };   then machines.<name>.system
# It needs nothing passed in (not even lib), so any file can import it.
{ forEditor ? false, defaultsOnly ? false }:

let
  hostsDir = ../../hosts;
  vault = import ./vault.nix { optional = true; };
  entries = if builtins.pathExists hostsDir then builtins.readDir hostsDir else { };
  legacy = builtins.filter
    (name: entries.${name} == "directory" && builtins.pathExists (hostsDir + "/${name}/default.nix"))
    (builtins.attrNames entries);
  migrated = if forEditor then [ ] else vault.hostNames;
  # A checkout file must never bring back a disabled vault host. The
  # editor still needs legacy defaults to let the user turn it back on.
  names = migrated ++ builtins.filter
    (n: !(builtins.elem n migrated) && (forEditor || vault.hostEnabled n)) legacy;

  defaults = {
    system = "nixos";
    access = "none";
    sudoReaders = [ ];
    architecture = "x86_64";
    batteryExist = false;
    consumableNetwork = false;
    syncthing = { };
    sync = {
      continueOnMobileData = true; pauseOnDataSaver = false; maxMobileSyncBytes = null; hotspotHost = null;
      continueOnBattery = true; minBatteryPercent = 0; pairs = [ ]; backups = [ ];
    };
    logs = { logPaths = [ ]; loggerTargets = [ ]; };
  };

  read = name:
    let
      file = import (hostsDir + "/${name}/default.nix");
      wanted = if builtins.isFunction file then builtins.functionArgs file else { };
      standIn = arg: throw ''
        hosts/${name}/default.nix: matrix.machine must be written in plain values, but it reads ${arg}.
        The flake and the other machines read it without building ${name}, where ${arg} is not there.'';
      args = builtins.mapAttrs (arg: _: if arg == "hostName" then name else standIn arg) wanted;
      # Ask the host for its real lists with symbolic paths. The editor
      # needs neither credentials nor the other machines' vault notes.
      paths = if !forEditor then { } else {
        matrixPaths = {
          home = "\${home}";
          homeOf = peer: "\${homeOf:${peer}}";
          cardRoot = "\${cardRoot}";
        };
      };
      body = if builtins.isFunction file then file (args // paths) else file;
      # These choices are also read before module evaluation (routing,
      # access and sync), so apply the same overrides as the host module.
      apply = import ./machine-settings.nix { inherit vault; hostName = name; };
      base = if builtins.elem name migrated then { } else body.matrix.machine or { };
      given = if forEditor then base else apply base ((vault.hostSettings name).machine or { });
    in
    defaults // given // {
      sync = defaults.sync // (given.sync or { });
      logs = defaults.logs // (given.logs or { });
      syncthing = builtins.mapAttrs (_: folder: { ignore = [ ]; requireMount = ""; fatDrive = false; } // folder)
        (given.syncthing or { });
    };
in
if defaultsOnly then defaults else builtins.listToAttrs (map (name: { inherit name; value = read name; }) names)
