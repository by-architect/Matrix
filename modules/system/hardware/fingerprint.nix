# fingerprint — the fingerprint reader, for sudo, login and the lock screen.
#
# How it works:
#   1. Runs fprintd, the daemon that owns the reader and keeps saved fingers.
#   2. NixOS then lets sudo, su, polkit and greetd take a finger. A finger that
#      does not match falls back to the password, so nobody gets locked out.
#   3. The lock screen gets its own login rule (dankshell-fprint, below).
#   4. Not the disk password at boot: that prompt runs before any of this.
#
# Use it:         import it in a host: imports = [ …/modules/system/hardware/fingerprint.nix ];
# Save a finger:  fprintd-enroll   (fprintd-list / fprintd-delete "$USER")
# This laptop's Goodix sensor needs its driver too: import ./gxfp instead (it
# brings this file with it).
{ config, lib, pkgs, ... }:

{
  config = {
    services.fprintd.enable = true;

    # The DMS lock screen asks for a finger through its own PAM context, and the
    # config it ships names pam_fprintd.so bare. That cannot resolve here:
    # libpam searches its own store lib/security, which holds pam_unix but not
    # pam_fprintd — hence "Module is unknown" on every retry, while the same
    # file's pam_unix line works fine.
    #
    # So give it a system service to find instead. The shell prefers
    # /etc/pam.d/dankshell-fprint when it exists, and NixOS writes absolute
    # store paths there. unixAuth is off on purpose: this stack answers one
    # question, "is this the right finger", and a password prompt inside it
    # would be a second, competing one.
    security.pam.services.dankshell-fprint = {
      fprintAuth = true;
      unixAuth = false;
    };

    # TOD (Touch OEM Drivers) is how vendors ship closed libfprint backends —
    # `services.fprintd.tod.enable` plus a driver package such as
    # pkgs.libfprint-2-tod1-goodix. Left off deliberately: that package carries
    # the Goodix USB sensors Dell ships, not this SPI one, so enabling it would
    # add a driver that cannot see this reader.
  };
}
