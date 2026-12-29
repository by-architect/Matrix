# Check the standalone service and mjolnir's selections without a private vault.
{ nixpkgs ? <nixpkgs> }:
let
  pkgs = import nixpkgs { };
  inherit (pkgs) lib;
  host = import ../hosts/mjolnir {
    inherit pkgs lib;
    config = server;
    inputs = { };
    hostName = "mjolnir";
    system = pkgs.stdenv.hostPlatform.system;
    pkgs-unstable = pkgs;
  };
  sample = address: {
    inherit address;
    imap = { host = "imap.example.invalid"; password = "unused"; };
  };
  evaluate = modules: (import (nixpkgs + "/nixos/lib/eval-config.nix") {
    system = pkgs.stdenv.hostPlatform.system;
    modules = modules ++ [ { boot.isContainer = true; system.stateVersion = "26.05"; } ];
  }).config;
  standalone = evaluate [
    ../modules/server/social
    { services.social.accountsFile = "/private/accounts"; }
  ];
  server = evaluate [
    ../matrix/system/social
    ../modules/server/synapse/github.nix
    ../modules/server/synapse/mail-fetch.nix
    {
      networking.hostName = "mjolnir";
      services.social = host.services.social;
      services.synapse.user = "owner";
      services.synapse.port = host.services.synapse.port;
      # The bridge derives mailbox names from the addresses. Give the project
      # a different alias, a namesake elsewhere and a neighbour at its provider.
      services.synapse.bridges.postmoogle.fetch.accounts = {
        desk = (sample "ByArchitect@one.example.invalid") // { domain = "disroot.org"; };
        personal = sample "ByArchitect@two.example.invalid";
        other = (sample "other@one.example.invalid") // { domain = "disroot.org"; };
      };
      services.nextcloud.port = host.services.nextcloud.port;
    }
  ];
  settings = service: builtins.fromJSON service.environment.SOCIAL_SETTINGS;
  check = server.systemd.services.matrix-social-check.serviceConfig.ExecStart;
  unit = server.systemd.services.matrix-server-social;
  socket = server.systemd.sockets.matrix-server-social;
  watcher = server.systemd.services.matrix-server-synapse-github;
  setup = server.systemd.services.matrix-social-accounts;
in
assert builtins.elem ../matrix/system/social host.imports;
assert builtins.elem ../modules/server/synapse/mail-fetch.nix host.imports;
assert standalone.systemd.services.matrix-server-social.serviceConfig.LoadCredential == [ "accounts:/private/accounts" ];
assert settings standalone.systemd.services.matrix-server-social ==
  { listName = "response"; mailboxes = [ ]; skipAutomaticMail = true; interval = 60; };
assert !(standalone.systemd.services ? matrix-server-synapse-github);
assert standalone.systemd.sockets.matrix-server-social.socketConfig.SocketUser == "root";
assert builtins.all (a: a.assertion) standalone.assertions;
assert settings unit ==
  { listName = "response"; mailboxes = [ "desk" ]; skipAutomaticMail = true; interval = 60; };
assert lib.hasInfix "UNIX-SENDTO:${watcher.environment.SOCIAL_SOCKET}" check.text;
assert lib.hasInfix ''"rescanMail":true'' check.text;
assert unit.serviceConfig.LoadCredential == [
  "accounts:/var/lib/matrix-social-accounts/accounts.json"
  "session:/var/lib/matrix-agent-tools/matrix-session.json"
];
assert unit.serviceConfig.DynamicUser && unit.serviceConfig.StateDirectoryMode == "0700";
assert lib.elem "matrix-social-accounts.service" unit.requires;
assert !(server.systemd.timers ? matrix-server-social);
assert lib.elem "multi-user.target" unit.wantedBy && unit.notSocketActivated;
assert unit.serviceConfig.Type == "exec" && unit.serviceConfig.Restart == "on-failure";
assert unit.serviceConfig.Sockets == [ "matrix-server-social.socket" ];
assert lib.elem "matrix-server-social.socket" unit.requires;
assert socket.listenDatagrams == [ watcher.environment.SOCIAL_SOCKET ];
assert socket.socketConfig.SocketUser == "owner" && socket.socketConfig.SocketMode == "0600";
assert lib.elem "matrix-server-social.socket" watcher.after;
assert server.systemd.paths.matrix-social-refresh.pathConfig.PathChanged ==
  [ server.services.social.accountsFile server.services.social.matrixSessionFile ];
assert server.systemd.paths.matrix-social-accounts.pathConfig.PathChanged == "/run/matrix-vault/vault.json";
assert lib.hasInfix "--argjson follow '[\"desk\"]'" setup.script;
assert setup.serviceConfig.User == "owner" && setup.serviceConfig.UMask == "0077";
assert lib.hasInfix "--arg port 8001" setup.script && lib.hasInfix "--arg matrixPort 8008" setup.script;
assert lib.hasInfix "/social.py" unit.serviceConfig.ExecStart;
true
