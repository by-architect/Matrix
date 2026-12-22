# monitor/package.nix — builds `matrix monitor` (the Rust crate in this
# folder) for ../default.nix, which puts it behind the matrix command. Only
# Cargo.toml, Cargo.lock and src/ go into the build, so changing the Nix
# files around it does not rebuild it.
#
# The crates come from Cargo.lock, each checked against its hash there:
# after `cargo update` (scripts/monitor.sh update) the next rebuild just
# fetches the new ones, no hash to fill in by hand.
{ lib, rustPlatform }:

rustPlatform.buildRustPackage {
  pname = "matrix-monitor";
  version = "1.0.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [ ./Cargo.toml ./Cargo.lock ./src ];
  };

  cargoLock.lockFile = ./Cargo.lock;

  meta = {
    description = "A live screen of every machine: what runs, moves, syncs and connects; health, security, sync and history";
    license = lib.licenses.gpl3Plus;
    mainProgram = "matrix-monitor";
    platforms = lib.platforms.linux;
  };
}
