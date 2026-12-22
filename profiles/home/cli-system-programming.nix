# cli-system-programming — compilers and debuggers for C/C++, Rust, Go and Zig.
#
# How it works:
#   1. Installs the toolchains, plus the GTK libraries Flutter Linux builds need.
#   2. Sets CC/CXX to gcc, and keeps cargo and Go output under ~/Opt.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ ../../profiles/home/cli-system-programming.nix ];
{ config, pkgs, lib, ... }:
{
  config = {
    home.packages = with pkgs; [
      # C/C++ toolchain
      # Do NOT add clang to any home module: clang and gcc both ship a `cc`
      # binary and collide. clang-tools is fine (it has no `cc`).
      clang-tools
      gcc
      cmake
      gnumake
      ninja
      meson
      autoconf
      automake
      libtool
      pkg-config

      # Flutter Linux development dependencies (GTK libraries)
      gtk3
      glib
      pcre2
      util-linux
      libselinux
      libsepol
      libthai
      libdatrie
      libxdmcp
      libxtst
      libxkbcommon
      dbus
      at-spi2-core
      libsecret

      # Rust
      rustc
      cargo
      rustfmt
      rust-analyzer
      clippy

      # Go
      go
      gopls
      golangci-lint
      # gotools  # Conflicts with ruby's 'bundle' command - install manually if needed

      # Zig
      zig
      zls

      # Debugging and profiling
      gdb
      lldb
      valgrind
      strace
      ltrace

      # Build tools
      ccache
      distcc
    ];

    home.sessionVariables = {
      CC = "gcc";
      CXX = "g++";
      CARGO_TARGET_DIR = "$HOME/Opt/cargo-target";
      GOPATH = "$HOME/Opt/go";
    };

    home.sessionPath = [
      "$HOME/.cargo/bin"
      "$HOME/Opt/go/bin"
    ];

    # Make sure ~/Opt exists; the Android SDK will not create it by itself.
    home.activation.ensureOptDirCargo = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
      mkdir -p "$HOME/Opt"
    '';
  };
}
