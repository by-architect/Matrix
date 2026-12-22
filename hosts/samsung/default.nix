# hosts/samsung/default.nix — samsung, a Samsung test phone, configured by Nixup (github:by-architect/nixup) like
# logos, with little on it: it is there to try apps and builds on. It reaches none of the others
# (matrix.machine.access below): your machines reach it (adb, SSH with their key, its home in their file manager), and it reaches none of them.
#
# How it works:
#   1. matrix.machine.system = "android" below, so the flake makes it nixupConfigurations.samsung. It is
#      built on a PC and applied on the phone through adb over the tailnet (ip and adbPort in the matrix-host-samsung vault note):
#        nx-rebuild-samsung                 (pulls the main checkout, then adb:<ssh.ip>:<adb.port>)
#        nix run '.#nixup-rebuild' -- switch --flake '.#samsung' --target-host adb:<ip>:5555
#      adb over the network and Tailscale come on with the first build, so that one goes over USB (USB debugging on,
#      the cable in): `nx-rebuild-samsung adb`. Every one after goes over the tailnet, from wherever the two are.
#   2. Tailscale only: it is a guest of the tailnet (it does not reach all), tagged tag:samsung with a key
#      of its own (the matrix-key-tailscale-samsung vault item), and the tailnet's access rules let it reach nothing while the
#      main machines reach it. Its apps get no route to the tailnet either (no tailnet-routes).
#   3. No android.strict: an app installed by hand (a test build through adb or pmc run) stays.
#   4. From the vault it gets only what is its own: its user, its Tailscale key, its host key (never matrix-ssh-main's, which
#      logs in to every machine) and the main machines' public keys, for adb and SSH. It has no key to log in anywhere.
#
#   1. Apps, packages and repositories
#   3. System settings
#   5. Scripts and services
{ config, lib, pkgs, ... }:
let
  # This phone's data (its vault note matrix-host-samsung), and what may reach what: net.reachedBy is the ones
  # that may reach it (your machines), net.reachable the ones it may reach (none).
  me = vault."matrix-host-samsung";   # this machine's data: its vault note (setup-vault-hosts.sh makes it)
  net = (import ../../matrix/helpers/network-helper.nix { }).forHost "samsung";
  vault = import ../../matrix/helpers/vault.nix { };   # the vault: vault.<item>.<field> (matrix vault list)
in
{
  # ==== 1. Apps, packages and repositories =====================================================
  imports = [
    ../../matrix/system/machine.nix                # what kind of machine this is (matrix.machine below)

    # SSH, as on every machine, by access: your machines log in with their key (as the user below, who may use
    # su: full access), keys only, on the port in its vault note, over the tailnet. Its host key is its own (the vault item
    # matrix-ssh-host-samsung: services.ssh.ownHostKey below).
    ../../matrix/system/ssh.nix

    # Tailscale, the same module as every machine's, as a guest (2. above): tagged tag:samsung, with the key in its
    # matrix-key-tailscale-samsung vault item. Every connection to it comes through here.
    ../../matrix/system/tailscale.nix
  ];

  # ── Secrets, from the vault ─────────────────────────────────────────────
  # Every secret this phone's modules take, set straight from the vault: nx-vault fetches it before every
  # build, on the machine that builds this phone.
  programs.tailscale.authKey = vault."matrix-key-tailscale-samsung".key;   # its own key: a guest (tag:samsung)
  services.ssh.ownHostKey = vault."matrix-ssh-host-samsung".key;        # its own SSH host key


  # No apps from a list yet: test builds go on by hand (adb install, pmc run) and stay, as there is no android.strict.
  # An app to keep on it goes here as on logos: its module in the imports above, or by name:
  #   android.packages.fdroid = with pkgs.fdroid; [ com.termux ];

  # ==== 3. System settings =====================================================================
  networking.hostName = "samsung";                # phone name: device name; picks its vault note matrix-host-samsung

  # What kind of machine this is (matrix/system/machine.nix), in plain values: the flake and the
  # other machines read it straight from this file.
  matrix.machine = {
    system = "android";
    architecture = "aarch64";
    access = "none";   # a test phone: it reaches none of the others (they reach it)
    batteryExist = true;
  };

  android.settings.developer = {
    enable = true;                                # Developer options shown
    verifyAdbApps = false;                        # test builds installed over adb are not sent off to be checked
  };

  # ==== 5. Scripts and services ================================================================
  # adb, over the network too (from each boot on): the PCs connect over the tailnet with `adb connect <ssh.ip>:5555`
  # (Tailscale passes it on to adb here), pmc's run finds it, and nixup-rebuild applies this config through it. Only the
  # machines that may reach this one (net.reachedBy: your machines) are let in without "Allow USB debugging?": each
  # one's adbKey in its vault note.
  android.adb = {
    enable = true;                                # adb on (USB debugging)
    port = me.adbPort;                            # over the tailnet: adb connect <phone>:5555
    trustedKeys = lib.concatMap (machine: lib.optional (machine.adbKey != null) machine.adbKey) (lib.attrValues net.reachedBy);
    forgetUnused = false;                         # keep the PCs (Android forgets one unused for 7 days)
  };

  # The login user (user in its vault note matrix-host-samsung), like the main phone: Nixup's own Android user, so it needs
  # no other app, and it may use su as Nixup may. The main machines' SSH logins are this user; its home is Nixup's
  # /home/<user>, which their /mnt/ssh-samsung shows.
  users.users.${me.user} = {
    isNormalUser = true;
    androidApp = "dev.nixup.manager";             # the uid of Nixup's app
    description = me.fullName or "";
    extraGroups = [ "inet" "everybody" "external_storage" ];   # network, and the shared storage
  };

  nixpkgs.hostPlatform = "aarch64-linux";         # the phone's processor: 64-bit ARM
}
