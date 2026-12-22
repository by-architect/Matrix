# path-picker/package.nix — builds the picker program (the Rust crate in
# this folder) for xdg-portal.nix. Only Cargo.toml, Cargo.lock and src/ go
# into the build, so changing the Nix files around it does not rebuild it.
#
# The crates come from Cargo.lock, each checked against its hash there:
# after `cargo update` (scripts/path-picker.sh update) the next rebuild just
# fetches the new ones, no hash to fill in by hand.
{ lib, rustPlatform }:

rustPlatform.buildRustPackage {
  pname = "matrix-path-picker";
  version = "2.0.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [ ./Cargo.toml ./Cargo.lock ./src ];
  };

  cargoLock.lockFile = ./Cargo.lock;

  meta = {
    description = "Keyboard file dialog: fuzzy search, tasks, and previews of almost anything";
    license = lib.licenses.gpl3Plus;
    mainProgram = "matrix-path-picker-tui";
    platforms = lib.platforms.linux;
  };
}
