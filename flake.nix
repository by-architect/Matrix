{
  description = "The matrix flake";

  # Where every package and module comes from. Versions are pinned in
  # flake.lock; `nix flake update` moves them forward.
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-26.11";
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";

    # Only the path picker's adbfs and jmtpfs need the previous snapshot.
    # NixOS 26.11 removed both along with the FUSE 2 library.
    phone-mounts.url = "github:nixos/nixpkgs/d2459b10f99a84d4807eb2be29a0bb2ff2330323";

    # The security tools profile (profiles/home/cli-penetration.nix) stays on
    # this nixos-unstable snapshot from 2026-12-16. The next one, 2026-12-24,
    # fails to build about 35 of its tools (Python's new metadata check,
    # Rust 1.100, Clang 23). Remove this once nixos-unstable builds them again.
    penetration-tools.url = "github:nixos/nixpkgs/23bf3288d87fd6d46b0f2ef6e7050b770839f5d6";

    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    quickshell = {
      url = "github:quickshell-mirror/quickshell";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    dms = {
      url = "github:AvengeMedia/DankMaterialShell";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    zen-browser.url = "github:0xc000022070/zen-browser-flake";

    # Disk layouts written as Nix: a host that imports its module (osiris)
    # describes its partitions in its own folder, and nixos-anywhere makes
    # them when it installs the machine over SSH.
    disko = {
      url = "github:nix-community/disko/latest";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Simple NixOS Mailserver: Postfix, Dovecot and Rspamd as one NixOS
    # module, which modules/server/mailserver sets up (osiris's mail). Its
    # branch must match the NixOS release above: move both together.
    nixos-mailserver = {
      url = "gitlab:simple-nixos-mailserver/nixos-mailserver/nixos-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Nixup (once called Seraph): the phone (hosts/logos, matrix.machine.system
    # = "android") configured like NixOS. Its Nix packages come from
    # this flake's nixpkgs (nixos-26.11), so the phone and the machines share
    # one pinned release.
    nixup = {
      url = "github:by-architect/nixup";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { nixpkgs, nixpkgs-unstable, home-manager, nixup, ... } @ inputs:
    let
      lib = nixpkgs.lib;

      # Every folder in hosts/ that holds a default.nix is a machine this
      # flake builds, named after the folder. Adding a machine is adding a
      # folder — nothing to register here. What kind of machine it is is the
      # matrix.machine its host file sets, read here without building it
      # (matrix/helpers/machines.nix): system "nixos" is a NixOS machine,
      # "android" a phone (configured by Nixup, built here, applied on the
      # phone by nixup-rebuild), "nix" Nix on another Linux (its user's Home
      # Manager alone); architecture is its processor.
      machines = import ./matrix/helpers/machines.nix { };
      hostModule = name: import ./matrix/helpers/configured-host.nix {
        inherit lib;
        hostName = name;
        system = machines.${name}.system;
      };
      namesOf = kind: builtins.attrNames (lib.filterAttrs (_: machine: machine.system == kind) machines);
      # The Nix system a NixOS or Nix machine is built for: x86_64-linux, aarch64-linux, …
      systemOf = name: "${machines.${name}.architecture}-linux";

      # nixos-unstable for each system, made once however many machines share it.
      pkgsUnstable = lib.genAttrs (lib.unique (map systemOf (builtins.attrNames machines)))
        (system: import nixpkgs-unstable { inherit system; config.allowUnfree = true; });

      # Every module gets hostName, the machine's folder name, as home-manager's
      # modules do: a module shared by the phone and the NixOS machines reads
      # its vault note host-<name> and its matrix.machine with it, without a
      # loop through config.networking.hostName.
      # Home Manager is imported as on the NixOS machines: Nixup runs its NixOS
      # module, so a phone has home-manager.users.<user> like they do.
      mkPhone = name: nixup.lib.nixupSystem {
        modules = [
          (hostModule name)
          home-manager.nixosModules.home-manager
        ];
        specialArgs = { inherit inputs; hostName = name; };
      };

      mkHost = name:
        let system = systemOf name; in
        lib.nixosSystem {
          inherit system;
          specialArgs = { inherit inputs system; pkgs-unstable = pkgsUnstable.${system}; hostName = name; };
          modules = [
            (hostModule name)
            ./matrix/system/system-helper
            home-manager.nixosModules.home-manager
          ];
        };

      # A machine with Nix but not NixOS: its host file is its user's Home
      # Manager configuration, applied with home-manager switch --flake.
      mkHome = name:
        let system = systemOf name; in
        home-manager.lib.homeManagerConfiguration {
          pkgs = import nixpkgs { inherit system; config.allowUnfree = true; };
          extraSpecialArgs = { inherit inputs system; pkgs-unstable = pkgsUnstable.${system}; hostName = name; };
          modules = [ (hostModule name) ];
        };
    in
    {
      # Build one with:
      #   sudo nixos-rebuild switch --flake '.#<host>' --impure
      # Use matrix build after the first install with scripts/install.sh.
      nixosConfigurations = lib.genAttrs (namesOf "nixos") mkHost;

      # matrix build <phone> runs the following command for a phone.
      #   nix run '.#nixup-rebuild' -- switch --flake '.#<phone>' --target-host <phone>
      nixupConfigurations = lib.genAttrs (namesOf "android") mkPhone;

      # Apply one on that machine with:
      #   home-manager switch --flake '.#<host>' --impure
      homeConfigurations = lib.genAttrs (namesOf "nix") mkHome;

      # Fetch private APKs here before the pinned Nixup sends the profile.
      apps.x86_64-linux.nixup-rebuild =
        let
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
          upstream = nixup.apps.x86_64-linux.nixup-rebuild;
        in upstream // {
          program = lib.getExe (pkgs.writeShellApplication {
            name = "matrix-nixup-rebuild";
            runtimeInputs = with pkgs; [ coreutils gh jq ];
            runtimeEnv = {
              NIXUP_REBUILD = upstream.program;
              DICIO_RELEASE = "${./modules/android/apps/dicio/release.json}";
            };
            text = builtins.readFile ./matrix/system/matrix/nixup-rebuild.sh;
          });
        };
    };
}
