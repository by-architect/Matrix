# Test the profile's Python libraries without a host or an F-Droid checkout.
# pmc limited nix build --no-link --impure --file tests/cli-fdroid-test.nix
let
  nixpkgs = (builtins.getFlake (toString ../.)).inputs.nixpkgs;
  pkgs = nixpkgs.legacyPackages.${builtins.currentSystem};
  profile = import ../profiles/home/cli-fdroid.nix {
    inherit pkgs;
    inherit (pkgs) lib;
    config = {};
    options = {};
  };
  python = pkgs.lib.findFirst (pkg: pkg.name == "fdroid-python")
    (throw "Missing fdroid-python in the F-Droid profile") profile.config.home.packages;
in
pkgs.runCommand "cli-fdroid-test" {} ''
  ${python}/bin/fdroid-python - <<'PY'
  from androguard.session import Session

  session = Session(db_url="sqlite:///:memory:")
  assert session.table_session.find_one(id=session.session_id) is not None
  PY
  touch "$out"
''
