{ config, pkgs, lib, inputs, system, pkgs-unstable, hostName, modulesPath, ... }:

# osiris — the public server, on Hetzner Cloud (Nuremberg, nbg1).
#
# The Hetzner server is closed (November 2026); this config stays, to bring
# it back. Then it runs the mail server (modules/server/mailserver), for
# your own domains; mail is on Disroot meanwhile. Vaultwarden moved to
# mjolnir, on the tailnet, and SimpleLogin (email aliases) is off: an alias
# domain only you use links all your aliases together.
# Besides those: boot, network, SSH, the user with zsh.
#
# It is not one of the trusted machines. Its vault note matrix-host-osiris says
# "public": true, so network-helper leaves it out of every other machine's
# lists: none of them lets it log in over SSH, mounts it or watches it. It
# imports none of the modules that put shared secrets into /nix/store, which
# every program here can read (ssh.nix and the ssh app carry the private key
# all machines share), and its password and Vaultwarden's admin token come
# as hashes from the vault (users.users.<user>.hashedPassword, vaultwarden's adminToken).
#
# Install (wipes the disk):  ~/Projects/MatrixProject/scripts/setup-server-nixos.sh
# Update it from the laptop: ~/Projects/MatrixProject/scripts/publish-server-release.sh
#
# The addresses and the network card come from its vault note matrix-host-osiris
# ("network"); the Hetzner firewall in front of it lets in SSH from home
# only, ping, and from everywhere: 25, 465 and 993 (mail), 80 and 443
# (certificates, Vaultwarden, webmail, the mail apps' setup).

let
  net = (import ../../matrix/helpers/network-helper.nix { }).forHost "osiris";
  user = vault."matrix-login-osiris".user;   # the main user: the name of its login item in the vault
  home = "/home/${user}";
  me = vault."matrix-host-osiris";   # this machine's data: its vault note (setup-vault-hosts.sh makes it)
  hostData = import ../../matrix/helpers/host-data.nix { };   # every machine's data, from their vault notes
  # Its internet card and public addresses, from its vault note.
  network = { inherit (me) interface ipv4 ipv6; };
  # The SSH port, from its vault note (sshPort), where the ssh-osiris alias
  # reads it too.
  sshPort = me.sshPort or 22;

  # Public keys only: who may log in. Never matrix-ssh-main's private key.
  configConverter = import ../../matrix/helpers/config-converter.nix { inherit lib; };
  authorizedKeys = pkgs.writeText "authorized_keys"
    (configConverter.asText vault."matrix-ssh-main".authorizedKeys);
  vault = import ../../matrix/helpers/vault.nix { };   # the vault: vault.<item>.<field> (matrix vault list)
  private = import ../../matrix/helpers/private-settings.nix { inherit vault; };
in
{
  imports = [
    (modulesPath + "/profiles/qemu-guest.nix")   # Hetzner Cloud is a QEMU/KVM machine
    inputs.disko.nixosModules.disko
    ./disk.nix                                   # its partitions (instead of hardware-configuration.nix)

    # ── Every machine ───────────────────────────────────────────────────────
    ../../modules/system/rules/sudo-rules.nix    # optional command sets from the vault
    ../../matrix/system/nx-vault                 # the vault, fetched before every build (vault.<item> above)
    ../../matrix/system/machine.nix              # what kind of machine this is (matrix.machine below)

    # Compressed swap in RAM: 2 GB of memory is little for a rebuild.
    ../../modules/system/hardware/common/zram.nix
    ../../modules/system/apps/earlyoom

    # Joins the tailnet (the same key as the other machines), but stays
    # reachable from the internet too: tailnetOnly is off below.
    ../../matrix/system/tailscale.nix

    # ── System services ─────────────────────────────────────────────────────
    ../../matrix/system/agent-host
    ../../matrix/system/fct-watch        # log file changes made by any program (matrix log file-watch)
    # ../../matrix/system/log-reporter   # off: it posts to synapse/logs.nix, which no host runs; synapse/matrix.nix posts these instead
    ../../matrix/system/matrix           # the `matrix` command
    ../../matrix/system/security-manager # starts, wrong passwords, logins not yours, devices on the network
    ../../matrix/system/storage-watch    # how full every disk is; a low one is a warning (matrix log storage)
    # Not matrix/system/ssh.nix, nor ssh-link (which brings it): its SSH (tailnet
    # only, no root, the shared host key) would shut this machine's public
    # SSH below, the updates from the laptop log in as root, and no other
    # machine lets osiris in to mount it anyway.

    # ── Server apps ─────────────────────────────────────────────────────────
    # Mail for your domains: Postfix, Dovecot, Rspamd, and Roundcube at
    # https://<mail host>. Domains, addresses and password hashes: below,
    # from the vault. `mail-dns` here prints the DNS records each domain needs.
    ../../modules/server/mailserver

    # Vaultwarden runs on mjolnir now, on the tailnet (its vault moved there
    # with it). Back here it would be at https://<vaultwarden.domain in
    # the vault>: nginx and Let's Encrypt in front, the admin page only
    # through SSH.
    # ../../modules/server/vaultwarden

    # SimpleLogin, email aliases, off: its aliases' domain
    # (<simplelogin.domain in the vault>) is yours alone, so it links them
    # all together; aliases on a shared domain (DuckDuckGo, SimpleLogin's own
    # service) do not. On, they reach your mailbox through the mail server
    # above; accounts: matrix-simplelogin-users in the vault
    # (publish-server-release.sh makes them).
    # ../../modules/server/simplelogin
  ];

  networking.hostName = "osiris";

  # What kind of machine this is (matrix/system/machine.nix), in plain values: the flake and the
  # other machines read it straight from this file.
  matrix.machine = {
    system = "nixos";
    architecture = "x86_64";
    access = "none";   # on the open internet: it reaches none of the others, and none trusts it
  };

  # ── Every machine ───────────────────────────────────────────────────────
  # What all the machines have; hosts/TEMPLATE.nix starts a new one with it.
  # Boot, Nix, the base tools and the firewall are in their sections below.
  # No Android phones over USB here, no desktop keyboard, and NetworkManager
  # is off (Network, below).

  # The main user: its name from the vault (matrix-login-osiris), its full name from
  # its vault note matrix-host-osiris. Only its password's hash comes from the vault
  # and reaches the store: this machine is on the open internet.
  users.users.${user} = {
    isNormalUser = true;
    description = me.fullName or "";
    # sudo only: no Wi-Fi to change, no phone on USB.
    extraGroups = lib.mkForce [ "wheel" ];
    shell = pkgs.zsh;
    # Its services run without a login: user services start at boot and
    # survive logout, like system services.
    linger = true;
    hashedPassword = vault."matrix-login-osiris".hashedPassword;
    openssh.authorizedKeys.keyFiles = [ authorizedKeys ];   # who may log in (SSH, below)
  };
  services.sudo.user = user;   # Matrix grants its own switch and cleanup commands separately
  programs.zsh.enable = true;   # the user's shell, enabled system-wide too

  # Time, language, keyboard: menus and messages in English; dates, numbers,
  # money and paper sizes the Turkish way (every LC_* but the language).
  time.timeZone = "Europe/Istanbul";
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = lib.genAttrs [
    "LC_ADDRESS" "LC_IDENTIFICATION" "LC_MEASUREMENT" "LC_MONETARY" "LC_NAME"
    "LC_NUMERIC" "LC_PAPER" "LC_TELEPHONE" "LC_TIME"
  ] (_: "tr_TR.UTF-8");
  console.keyMap = "trq";

  # Lets downloaded, non-Nix programs run (Mason's language servers in nvim,
  # prebuilt SDK tools). These two libraries are what they need.
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [ stdenv.cc.cc.lib zlib ];
  programs.ssh.startAgent = true;   # one SSH agent per login, so a key is typed once per session

  # Home-manager runs for the main user; its apps and services are in
  # home-manager.users.${user} at the end.
  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    backupFileExtension = "backup-$(date +%Y%m%d)";
    extraSpecialArgs = { inherit inputs system pkgs-unstable hostName; };
  };

  # ── Boot ────────────────────────────────────────────────────────────────
  # UEFI with systemd-boot. The firmware's boot entries are Hetzner's: it
  # starts whatever is at EFI/BOOT/BOOTX64.EFI on the disk, which bootctl
  # always writes, so the EFI variables are left alone.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = false;
  boot.loader.systemd-boot.configurationLimit = 10;   # the ESP is 512 MB
  boot.initrd.availableKernelModules = [ "ahci" "xhci_pci" "virtio_pci" "virtio_scsi" "sd_mod" "sr_mod" ];
  # Messages on Hetzner's web console (the screen) and its serial line.
  boot.kernelParams = [ "console=ttyS0,115200" "console=tty1" ];

  # ── Network ─────────────────────────────────────────────────────────────
  # Hetzner gives IPv4 by DHCP and IPv6 not at all: the address from the
  # server's /64 is set here, with the gateway every Hetzner server has,
  # fe80::1. NetworkManager is off: the random MAC address the other machines
  # give it would get no address from Hetzner's DHCP.
  networking.networkmanager.enable = false;
  networking.useNetworkd = true;
  networking.useDHCP = false;
  systemd.network.networks."10-wan" = {
    matchConfig.Name = network.interface;
    networkConfig.DHCP = "ipv4";
    address = [ "${network.ipv6}/64" ];
    routes = [ { Gateway = "fe80::1"; } ];
    linkConfig.RequiredForOnline = "routable";
  };
  # Names come from Hetzner's resolvers (DHCP). No LLMNR or mDNS: they answer
  # name questions from the local network, which here is the internet.
  # (The mail server switches resolved off while it is imported, and its own
  # resolver, kresd, answers instead: spam blocklists do not answer shared
  # resolvers like Hetzner's.)
  services.resolved = {
    enable = true;
    settings.Resolve = {
      LLMNR = false;
      MulticastDNS = false;
    };
  };

  # ── Firewall ────────────────────────────────────────────────────────────
  # On the tailnet, and on the internet too: tailnetOnly would close every
  # port opened for all cards, SSH among them. With it off, tailscale.nix
  # leaves the firewall off by default, so it is turned on here.
  programs.tailscale.tailnetOnly = false;
  networking.firewall = {
    enable = true;
    # The ports the user's home-manager apps ask for
    # (modules/home-manager/firewall.nix): a home-manager module cannot open
    # the firewall itself.
    inherit (config.home-manager.users.${user}.networking.firewall)
      allowedTCPPorts allowedUDPPorts allowedTCPPortRanges allowedUDPPortRanges;
  };

  # ── SSH ─────────────────────────────────────────────────────────────────
  # Keys only, on the port in its vault note (sshPort), from the
  # internet (the Hetzner firewall opens it to the home address alone) and
  # over the tailnet. The host keys are made here, on first boot, never
  # shared with the other machines. root may log in with a key, for
  # nixos-anywhere and the updates from the laptop. Hetzner's web console
  # (the user's password) is the way in when SSH is not.
  services.openssh = {
    enable = true;
    ports = [ sshPort ];
    openFirewall = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "prohibit-password";
      AllowUsers = [ "root" user ];
      X11Forwarding = false;
    };
  };
  # The user's own keys are in its setting above (Every machine).
  users.users.root.openssh.authorizedKeys.keyFiles = [ authorizedKeys ];

  # Addresses that keep failing SSH are shut out for a while.
  services.fail2ban.enable = true;

  # Every user and password comes from this config, none made by hand.
  users.mutableUsers = false;

  # ── Programs ─────────────────────────────────────────────────────────────────

  services.matrix.cleanAbovePercent = 94;
  services.matrix.securityUpdates.enable = true;
  services.matrix.logger = {
    enable = true;             # copy chosen journal logs into files
    directory = "${home}/.local/share/matrix";
  };

  # Log lines sent into Matrix rooms, for log-reporter (off: its import is
  # commented out above). Uncomment both to bring it back.
  # services.log-reporter.sources = [
  #   {
  #     name = "sync";
  #     path = "${home}/.local/share/matrix/osiris-sync_backup_logs.json";
  #     match = {
  #       status = [ "fail" "warn" ];
  #     };
  #     fields = [ "name" "source" "target" "size" "log" ];
  #   }
  #   {
  #     name = "sync";
  #     path = "${home}/.local/share/matrix/osiris-syncthing.json";
  #     match = {
  #       status = [ "fail" "warn" ];
  #     };
  #     fields = [ "name" "source" ];
  #   }
  #   { name = "system"; path = "${home}/.local/share/matrix/osiris-boot.json"; style = "power"; }
  #   { name = "network-security"; path = "${home}/.local/share/matrix/osiris-login.json"; style = "ssh"; }
  #   {
  #     name = "network-security";
  #     path = "${home}/.local/share/matrix/osiris-network_device_log.json";
  #     match = {
  #       status = [ "fail" "warn" ];
  #     };
  #     fields = [ "data" ];
  #   }
  # ];

  services.security-manager.networkScanInterval = "1min";

  # The mail server's domains, addresses (each with its password's hash, never
  # the password), aliases and forwards are private, so they are in the vault:
  # the item matrix-mail-server, its field settings, which make-mail-account.sh (in
  # the project's scripts folder) writes.
  services.mailserver =
    let mail = vault.json "matrix-mail-server" "settings"; in
    {
      domains = mail.domains or [ ];
      accounts = mail.accounts or { };
      aliases = mail.aliases or { };
      forwards = mail.forwards or { };
      publicInterface = network.interface;   # the card that faces the internet (its vault note)
    }
    // lib.optionalAttrs (mail ? hostName) { inherit (mail) hostName; };

  # ── Nix ─────────────────────────────────────────────────────────────────
  nix.package = pkgs.nix;
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  nixpkgs.config.allowUnfree = true;
  # The disk is 40 GB: old generations go after two weeks.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  nix.optimise.automatic = true;

  # Tools for root and every user. The second line are the small tools every
  # machine has; moreutils is there for `sponge`.
  environment.systemPackages = with pkgs; [
    tmux gdu rsync jq dnsutils
    git vim neovim unzip curl wget htop moreutils
  ];

  # ── Secrets, from the vault ─────────────────────────────────────────────
  # Every secret this machine's modules take, set straight from the vault:
  # nx-vault fetches it before every build. The user's own (ssh, git,
  # Syncthing, …) are in home-manager.users below.

  # This machine: how it joins the tailnet. (Its user's password hash is the
  # user's own setting, under "Every machine".)
  programs.tailscale.authKey = vault."matrix-key-tailscale".key;

  # ── The user (home-manager) ─────────────────────────────────────────────
  home-manager.users.${user} = {
    imports = [
      ../../modules/home-manager/firewall.nix                # the ports its apps ask for (opened above)

      ../../matrix/home/project-manager    # the `pm` command
      ../../matrix/home/sync-backup-manager   # pairs and backups: none here (matrix.machine.sync)
      ../../matrix/home/syncthing          # folders: none here (matrix.machine.syncthing)
      ../../modules/home-manager/services/tmux-activity


      ../../modules/home-manager/apps/git
      ../../modules/home-manager/apps/glab           # GitLab command line (token in the vault)
      ../../matrix/home/zsh
      ../../matrix/home/ssh
      ../../modules/home-manager/apps/tmux           # (also saves the sessions at shutdown)
      ../../modules/home-manager/apps/nvim
      ../../matrix/home/fct
      # ../../modules/home-manager/apps/python
    ];

    home.username = user;
    home.homeDirectory = home;
    home.stateVersion = "25.05";
    programs.home-manager.enable = true;   # the `home-manager` command
    services.project-manager.pmc.enable = true;   # local matrix build and matrix update use pmc limited

    programs.git.settings.user = private.gitUser;

    # Host keys accepted by hand on any machine: in the vault (the item
    # matrix-ssh-known-hosts, its field hosts), where known-hosts-import files them.
    programs.ssh.acceptedHosts = vault.json "matrix-ssh-known-hosts" "hosts";

    # ── Secrets, from the vault (this user's) ─────────────────────────────
    # The main key pair: its ~/.ssh gets it from the ssh app, as on every
    # machine of no group (matrix/home/ssh, 1.); who may log in
    # and the known host keys; its public half also checks signed commits (git).
    programs.ssh.privateKey = vault."matrix-ssh-main".key;
    programs.ssh.publicKey = vault."matrix-ssh-main".pub;
    programs.ssh.authorizedKeys = vault."matrix-ssh-main".authorizedKeys;
    programs.ssh.knownHosts = vault."matrix-ssh-main".knownHosts;
    programs.ssh.knownHostsOld = vault."matrix-ssh-main".knownHostsOld;
    programs.git.allowedSigningKey = vault."matrix-ssh-main".pub;
    programs.glab.token = vault."gitlab.com".key;
    programs.glab.host = vault."gitlab.com".host;
    # Syncthing: this machine's identity, and the devices it pairs with, by their id.
    services.syncthing.deviceKey = vault."matrix-syncthing-osiris".key;
    services.syncthing.deviceCert = vault."matrix-syncthing-osiris".cert;
    services.syncthing.deviceIds.osiris = vault."matrix-syncthing-osiris".id;
  };

  # The NixOS release first installed here. Never change it.
  system.stateVersion = "26.05";

  # The mail server's data layout first set up here (its 26.05 release).
  # Never lower it; raise it only as a build error from it says, after the
  # migration it names.
  mailserver.stateVersion = 5;
}
