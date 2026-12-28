# Render the real scripts without building packages, contacting a host or reading the vault.
# They follow the hosts of the repo this file is in. This repo's own let Data Saver alone hold sync
# back. sample = true: the made-up hosts sync-network-test.sh writes, which use the optional limits.
{ work, sample ? false, lib ? import <nixpkgs/lib> }:
let
  machines = import ../matrix/helpers/machines.nix { };
  mobile = import ../matrix/helpers/mobile-data-helper.nix { inherit lib; };
  # Check that the typed options agree with the values read directly by peers.
  configOf = name: (lib.evalModules {
    modules = [ ../matrix/system/machine.nix { matrix.machine = machines.${name}; } ];
  }).config.matrix.machine;
  pkgs = {
    openssh = work;
    rsync = work;
    gnugrep = work;
    findutils = work;
    writeText = _: _: "/dev/null";
    writeShellApplication = app: app.text;
    writeShellScript = _: text: text;
  };
  guard = hostName:
    let
      machine = machines.${hostName};
      module = import ../matrix/home/syncthing {
        inherit pkgs hostName;
        lib = lib // { makeBinPath = _: "${work}/bin"; };
        config = {
          services.syncthing = {
            mobileData = mobile.allowed machine;
            configDir = "${work}/state/syncthing";
            guiAddress = "unix://${work}/syncthing.sock";
          };
          users.users.test.home = work;
        };
      };
      units = module.config.systemd;
    in if machine.system == "android" then units.services.syncthing-guard.script
       else assert units.user.services.syncthing-guard.condition;
         units.user.services.syncthing-guard.content.Service.ExecStart;

  runner = hostName: pair:
    let
      module = import ../matrix/home/sync-backup-manager {
        inherit lib pkgs hostName;
        config = {
          home = { username = "test"; homeDirectory = work; };
          services.sync-backup-manager = {
            logPath = "${work}/sync.log";
            pairs = (lib.evalModules { modules = [{
              options.pairs = module.options.services.sync-backup-manager.pairs;
              config.pairs = [ ({
                name = "files";
                source.path = "${work}/source";
                target.path = "${work}/target";
                interval = "1h";
                silent = true;
                minFreeSpaceMB = 0;
              } // pair) ];
            }]; }).config.pairs;
            backups = [ ];
            notify.enable = false;
          };
        };
      };
    in lib.removeSuffix "/bin/sync-backup-manager-sync-files"
       module.config.systemd.user.services.matrix-sync-backup-manager-sync-files.Service.ExecStart;
in
assert (configOf "logos").sync.pauseOnDataSaver;
assert (configOf "nebuchadnezzar").sync.hotspotHost == "logos";
assert sample || lib.all (name: let sync = (configOf name).sync; in sync.continueOnMobileData && sync.maxMobileSyncBytes == null)
  (lib.attrNames machines);
assert !(mobile.policy { machine = machines.mjolnir; }).active;
{
  phone = guard "logos";
  laptop = guard "nebuchadnezzar";
  pull = runner "mjolnir" {
    source = { host = "logos"; path = "${work}/source"; };
    move = "10d";
  };
  copy = runner "nebuchadnezzar" { };
  tree = runner "nebuchadnezzar" { loopTree = true; };
  server = runner "mjolnir" { };
  logs = runner "mjolnir" { source = { host = "nebuchadnezzar"; path = "${work}/source"; }; };
  timers = ''
    log() { echo "$*"; }
    ${mobile.dataSaverCheck "nebuchadnezzar"}
    echo running
  '';
}
