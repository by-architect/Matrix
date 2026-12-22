# cli-fdroid — tools for building and publishing F-Droid apps.
#
# How it works:
#   1. Installs adb, apksigner, gh, glab, sshpass and the packaged `fdroid`
#      command.
#   2. Adds `fdroid-python`, a Python with fdroidserver's libraries, to run a
#      local checkout: cd ~/Opt/fdroidserver && fdroid-python -m fdroidserver
#   3. The checkout is cloned by hand (see the note at the bottom).
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/cli-fdroid.nix ];
{ config, options, pkgs, lib, ... }:
let
  # sqlalchemy is pinned to 1.4, like nixpkgs' own fdroidserver does: with 2.x
  # androguard's dependency `dataset` is marked broken and nothing evaluates.
  # The library list follows install_requires in the checkout's setup.py.
  fdroidPythonEnv = (pkgs.python3.override {
    packageOverrides = self: super: {
      sqlalchemy = self.sqlalchemy_1_4;
    };
  }).withPackages (ps: with ps; [
    androguard
    asn1crypto
    defusedxml
    gitpython
    oscrypto
    paramiko
    pillow
    platformdirs
    progress
    puremagic
    python-vagrant
    pyyaml
    qrcode
    requests
    ruamel-yaml
    sdkmanager
    yamllint
  ]);

  # Its own name, not a second `python3`: the python app already installs one,
  # and two bin/python3 files collide when the profile is built.
  fdroid-python = pkgs.writeShellScriptBin "fdroid-python" ''
    exec ${fdroidPythonEnv}/bin/python3 "$@"
  '';
in
{
  config = {
    # No udev rules needed: systemd already gives the user access to a phone.
    home.packages = with pkgs; [
      android-tools  # adb, fastboot
      apksigner
      gh
      glab
      # Publish scripts upload a repository to its server over SSH with a
      # password (Dejavu's publish-apk-release.sh).
      sshpass

      # The packaged `fdroid` does the real work; the checkout is for reading
      # and patching.
      fdroidserver

      # A Python that can import the checkout. Python libraries put straight
      # into home.packages are not seen by any Python, so this is needed.
      fdroid-python
    ];

    # The checkout is cloned and pulled by hand, not by git-sync (a timed pull
    # would rebase work in progress):
    #   git clone https://gitlab.com/fdroid/fdroidserver.git ~/Opt/fdroidserver
    # Do not put the checkout on PATH: its own `fdroid` would run with a Python
    # that lacks these libraries, and hide the packaged one.
  }
  # pmc builds with the tools this profile brings, so it comes with them
  # wherever pm is imported (matrix/home/project-manager).
  // lib.optionalAttrs (options ? services.project-manager.pmc.enable) {
    services.project-manager.pmc.enable = lib.mkDefault true;
  };
}
