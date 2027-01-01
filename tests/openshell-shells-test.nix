# Evaluate the actual NixOS modules without a host vault, Docker or a running gateway.
{ nixpkgs ? <nixpkgs>, nixpkgs-unstable ? null }:
let
  pkgs = import nixpkgs { };
  # Offline shells may only have the stable input. Supply both pins to
  # check the version and package used by the actual hosts.
  unstable = if nixpkgs-unstable == null then pkgs else import nixpkgs-unstable { };
  # Both launch paths must use the stock package so Nix can fetch it from the cache.
  codex = unstable.codex;
  shared = builtins.fromTOML (builtins.readFile ../modules/home-manager/apps/codex/claude-defaults.toml);
  inherit (pkgs) lib;
  desktopArgs = {
    inherit lib;
    pkgs = pkgs // {
      writeShellScriptBin = name: text: { inherit name text; outPath = "/test/${name}"; };
    };
    pkgs-unstable = unstable;
    config = {
      home.homeDirectory = "/home/owner";
      programs.codex.cliproxyapi.apiKey = "";
      lib.dag.entryAfter = _: script: script;
    };
  };
  desktop = import ../modules/home-manager/apps/codex desktopArgs;
  terminal = import ../profiles/home/cli-base.nix (desktopArgs // {
    pkgs-unstable = unstable // { claude-code = pkgs.writeShellScriptBin "claude" ""; };
  });
  script = module: name: (lib.findFirst (p: p.name == name) null module.config.home.packages).text;
  launcher = lib.splitString "\n" (script desktop "codex");
  codexDirect = script desktop "codex-direct";
  claudeDirect = script terminal "claude-direct";
  desktops = { laptop = "192.0.2.10"; };
  baseEnv = { HOME = "/sandbox"; SHELL = "/bin/bash"; XDG_CONFIG_HOME = "/sandbox/.config"; };
  base = import (nixpkgs + "/nixos/lib/eval-config.nix") {
    system = pkgs.stdenv.hostPlatform.system;
    specialArgs.pkgs-unstable = unstable;
    modules = [
      ../modules/server/openshell
      {
        boot.isContainer = true;
        system.stateVersion = "26.05";
        networking.hostName = "local";
        users.users.owner = { isNormalUser = true; uid = 1001; };
        # Check the actual image inputs too. Empty option defaults alone
        # would not catch accidental inheritance from the gateway image.
        nixpkgs.overlays = [ (final: prev: {
          writeShellApplication = args:
            assert args.name != "matrix-shell" ||
              lib.all (pkg: lib.elem pkg args.runtimeInputs) [ final.wl-clipboard final.tmux ];
            assert !(lib.elem args.name [ "matrix-project-packages" "matrix-t3code-setup" ])
              || lib.hasInfix "/bin/matrix-load-image " args.text;
            prev.writeShellApplication args;
          writeText = name: text:
            let spec = builtins.fromJSON (builtins.unsafeDiscardStringContext text);
            in
            assert name != "matrix-shells.json" || !(spec ? notes) || spec.notes.sshClipboardClients == desktops;
            assert name != "project-shell.json" ||
              (lib.hasSuffix "-prepare-project-image" spec.prepareImage
                && lib.hasSuffix "/bin/matrix-project-packages" spec.packageBuilder
                && spec.skillSettings.android == android
                && spec.projectSkills == { Matrix = [ "android" ]; }
                && lib.intersectLists androidOnly spec.defaultPackages == [ ]
                && lib.all (tool: lib.elem tool spec.defaultPackages) [ "openjdk" "gradle" "kotlin" "flutter" ]
                && !lib.any (lib.hasPrefix "ANDROID_") spec.agentEnv);
            assert name != "openshell-notes.json" || !(spec ? sshClipboardClients);
            assert !(lib.elem name [ "openshell-notes.json" "openshell-custom.json" "openshell-shared.json" ])
              || !(spec ? agentHomes);
            assert name != "openshell-project-manager.json" || spec.agentHomes == [ "codex" ];
            assert name != "openshell-both.json" || (spec.agentHomes == [ "codex" "claude" ] && spec.uid == "1001");
            assert name != "openshell-both.json" || spec.paths == [ {
              source = "${files.skillState "/home/owner" ../matrix/skills}/matrix";
              target = "/sandbox/skills/matrix";
              readOnly = false;
            } ];
            assert name != "openshell-both-policy.yaml" ||
              spec.filesystem_policy.read_write == [
                "/tmp" "/dev/null" "/dev/pts" "/dev/ptmx" "/sandbox/skills/matrix"
              ];
            prev.writeText name text;
          dockerTools = prev.dockerTools // {
            streamLayeredImage = args:
              assert args.name != "localhost/matrix-shell-notes" || (
                args.contents == [ final.dockerTools.binSh final.bashInteractive final.coreutils final.gnutar ]
                && args.config.Env == [ "HOME=/sandbox" "SHELL=/bin/bash" "XDG_CONFIG_HOME=/sandbox/.config" ]
                && args.config.Cmd == [ "/bin/bash" ]
                && lib.hasInfix "sandbox:x:1001:1000:sandbox:/sandbox:/bin/bash" args.extraCommands
                && !(lib.hasInfix "merge-codex" args.extraCommands)
                && !(lib.hasInfix "sandbox/.config" args.extraCommands)
              );
              assert args.name != "localhost/matrix-shell-worker" || (
                args.config.Cmd == [ "/bin/python3" "-m" "http.server" ]
                && lib.elem "SHELL=/bin/sh" args.config.Env
              );
              assert args.name != "localhost/matrix-shell-both" || (
                lib.all (home: lib.hasInfix "ln -s /sandbox/skills/matrix sandbox/.${home}/skills/matrix"
                  args.extraCommands) [ "codex" "claude" ]
                && lib.hasInfix "etc/claude-code/managed-settings.json" args.extraCommands
              );
              assert args.name != "localhost/matrix-shell-editors" || (
                lib.hasInfix "sandbox/.vimrc" args.extraCommands
                && lib.hasInfix "sandbox/.config/nvim/init.lua" args.extraCommands
                && !(lib.hasInfix "glab-cli" args.extraCommands)
                && !(lib.hasInfix "etc/gitconfig" args.extraCommands)
              );
              assert args.name != "localhost/matrix-shell-project-manager" || (
                lib.hasInfix "etc/gitconfig" args.extraCommands
                && lib.hasInfix "sandbox/.codex/skills/manage-inbox" args.extraCommands
                && !(lib.hasInfix "plan-inbox" args.extraCommands)
                && lib.hasInfix "sandbox/.config/glab-cli/config.yml" args.extraCommands
                && !(lib.hasInfix "notmuch" args.extraCommands)
                && lib.hasInfix "etc/codex/config.toml" args.extraCommands
                && lib.hasInfix "etc/openshell/merge-codex" args.extraCommands
                && lib.hasInfix "install -d -m700 sandbox/.codex" args.extraCommands
                && lib.hasInfix "openshell-project-manager-instructions.md" args.extraCommands
                && lib.hasInfix "sandbox/.codex/AGENTS.md" args.extraCommands
                && !(lib.hasInfix "sandbox/.claude/CLAUDE.md" args.extraCommands)
                && lib.elem "CODEX_HOME=/sandbox/.codex" args.config.Env
                && lib.elem codex args.contents
                && lib.any (v: lib.hasPrefix "VISUAL=" v && lib.hasSuffix "-codex-nvim" v) args.config.Env
                && lib.all (name: lib.hasInfix "etc/openshell/${name}" args.extraCommands) [ "gh" "glab" ]
                && lib.elem final.dockerTools.caCertificates args.contents
                && !(lib.hasInfix "sandbox/.config/nvim" args.extraCommands)
                && lib.hasInfix "chown -R 1001:1000 sandbox" args.fakeRootCommands
              );
              assert args.name != "localhost/matrix-shell-planner" || (
                args.config.Cmd == [ "/bin/planner" ]
                && lib.hasInfix "sandbox/.codex/skills/plan-inbox" args.extraCommands
                && !(lib.hasInfix "manage-inbox" args.extraCommands)
                && !(lib.hasInfix "etc/gitconfig" args.extraCommands)
              );
              assert !(lib.elem args.name [ "localhost/matrix-shell-custom" "localhost/matrix-shell-shared" ])
                || (!(lib.hasInfix "merge-codex" args.extraCommands)
                    && !(lib.hasInfix "sandbox/.codex/AGENTS.md" args.extraCommands));
              prev.dockerTools.streamLayeredImage args;
          };
        }) ];
        services.openshell = {
          user = "owner";
          address = "127.0.0.1";
          dnsName = "local.test";
          proxyKey = "unused";
          proxyPort = 8017;
          claudePackage = pkgs.runCommand "claude-code-1" { } "mkdir $out";
          sandboxPackages = [ pkgs.curl ];
        };
      }
    ];
  };
  configure = shells: (base.extendModules {
    modules = [ { services.openshell = { inherit shells; sshClipboardClients = desktops; }; } ];
  }).config;
  legacy = (base.extendModules {
    specialArgs.inputs.nixpkgs-unstable = toString (if nixpkgs-unstable == null then nixpkgs else nixpkgs-unstable);
    modules = [ ../modules/server/t3code {
      options.home-manager = lib.mkOption {
        type = lib.types.attrs;
        default.users.owner = {
          services.project-manager = { projectsRoot = "/home/owner/Projects"; sandboxPackages = [ ]; };
          programs.glab.host = "gitlab.example.invalid";
          programs.tmux = {
            sharedConfig = ""; terminal = "tmux-256color"; baseIndex = 1; keyMode = "vi";
            mouse = false; aggressiveResize = false; clock24 = true; prefix = "C-b";
            escapeTime = 10; disableConfirmationPrompt = false;
          };
        };
      };
      config.services.t3code = {
        inherit (laptop.services.t3code) skillPool skillSettings projectSkills;
        sshClipboardClients = desktops;
        projectHosts = [ "local" ];
        address = "127.0.0.1";
      };
    } ];
  }).config;
  project = legacy.systemd.services.matrix-project-shell-image;
  android = import ../matrix/skills/android/shell.nix;
  androidOnly = [ "aapt" "android-tools" "apksigner" "bundletool" "fdroidserver" ];
  services = config: lib.filterAttrs (name: _: lib.hasPrefix "matrix-openshell-shell-" name)
    config.systemd.services;
  errors = config: map (c: c.message) (lib.filter (c: !c.assertion) config.assertions);

  login = { name = "notes"; };
  configured = configure [
    login
    {
      name = "worker";
      packages = [ pkgs.python3 ];
      command = [ "/bin/python3" "-m" "http.server" ];
      environment.DATA = "/sandbox/data";
      environment.SHELL = "/bin/sh";
      paths = [ { source = "~/My data"; target = "/sandbox/data"; } ];
      network = true;
      providers = [ "example" ];
    }
  ];
  notes = builtins.head configured.services.openshell.shells;
  worker = builtins.elemAt configured.services.openshell.shells 1;
  units = services configured;
  gateway = configured.systemd.services.docker-matrix-server-openshell;
  gatewayImages = configured.systemd.services.matrix-openshell-images;
  setup = configured.systemd.services.matrix-server-openshell-setup;
  modelCheck = configured.systemd.services.matrix-server-openshell-check;
  checkUnit = "matrix-server-openshell-check.service";
  noCheck = settings: let
    services = (base.extendModules { modules = [ { services.openshell = settings; } ]; }).config.systemd.services;
  in !(services ? matrix-server-openshell-check)
    && !(lib.elem checkUnit services.matrix-server-openshell-setup.wants);
  imageService = config: name: config.systemd.services."matrix-openshell-image-${name}";
  waitsFor = unit: dependency: lib.elem dependency unit.after && lib.elem dependency unit.requires;
  usesImage = config: name: let
    unit = config.systemd.services."matrix-openshell-shell-${name}";
    image = imageService config name;
  in waitsFor unit "matrix-openshell-image-${name}.service"
    && waitsFor image "matrix-server-openshell-setup.service"
    && lib.hasInfix "/bin/matrix-load-image localhost/matrix-shell-${name}:" image.serviceConfig.ExecStart;
  # A client forwards the two sockets. The server shares local ones.
  laptop.services = {
    t3code = {
      skillPool = ../matrix/skills;
      skillSettings.android = android;
      projectSkills.Matrix = [ "android" ];
    };
    openshell.shells = [
      (import ../matrix/helpers/project-manager-shell.nix {
        inherit pkgs;
        projects = "~/Projects";
        mailSocketDir = "/var/lib/matrix-synapse-mail";
        tasksSocketDir = "/var/lib/matrix-nextcloud-tasks";
      })
    ];
  };
  withTools = configure (laptop.services.openshell.shells ++ [
    { name = "editors"; packages = [ pkgs.vim pkgs.neovim ]; environment.EDITOR = "vim"; }
    { name = "draft"; packages = [ pkgs.codex pkgs.neovim ]; }
    { name = "public"; packages = [ pkgs.glab ]; autoCredentials = false; }
    { name = "github"; packages = [ pkgs.gh ]; providers = [ "matrix-github" "example" ]; }
    { name = "both"; packages = [ pkgs.codex (pkgs.runCommand "claude-code-1" { } "mkdir $out") ];
      skills = [ ../matrix/skills/matrix ]; }
    { name = "custom"; packages = [ pkgs.codex ]; environment.CODEX_HOME = "/sandbox/custom"; }
    { name = "shared"; packages = [ pkgs.codex ]; paths = [
      { source = "~/other"; target = "/sandbox/.codex"; }
    ]; }
    { name = "custom-claude"; packages = [ (pkgs.runCommand "claude-code-1" { } "mkdir $out") ];
      environment.CLAUDE_CONFIG_DIR = "/sandbox/other"; }
    { name = "partial"; packages = [ pkgs.codex ]; paths = [
      { source = "~/sessions"; target = "/sandbox/.codex/sessions"; }
    ]; }
    { name = "empty"; }
  ]);
  shellsByName = cfg: lib.listToAttrs (map (shell: lib.nameValuePair shell.name shell) cfg.services.openshell.shells);
  tools = shellsByName withTools;
  manager = tools.project-manager;
  toolUnits = services withTools;
  # Inspect the script before writeShellApplication builds it. Project actions
  # keep their existing meaning even if a local shell shares their name.
  pm = import ../matrix/home/project-manager {
    inherit lib;
    pkgs = pkgs // {
      writeShellApplication = args: args;
      runCommand = name: args: script:
        if lib.elem name [ "pmc-stores" "fdroid-submit" ] then
          assert !(lib.hasInfix "-fdroidserver-" script);
          "/test/${name}"
        else pkgs.runCommand name args script;
    };
    config.services.project-manager = { projectsRoot = "/projects"; pmc = { enable = false; buildMemory = "25%"; }; };
    osConfig.services = {
      openshell = { shells = [ manager { name = "codex"; } { name = "skill"; } { name = "config"; } ]; package = "/local"; };
      t3code.projectHosts = [ "local" ];
    };
  };
  hostPm = (builtins.head pm.config.home.packages).text;
  sandboxPm = (builtins.head pm.options.services.project-manager.sandboxPackages.default).text;
  sandboxPmc = (builtins.elemAt pm.options.services.project-manager.sandboxPackages.default 1).text;
  # Supply the server modules with synthetic accounts. The unrelated
  # vision service normally imported by agent-tools needs nixpkgs-unstable.
  server = base.extendModules {
    modules = [
      ({ config, lib, ... }@args: (import ../modules/server/synapse/agent-tools.nix args) // { imports = [ ]; })
      ({ config, lib, ... }@args: (import ../modules/server/nextcloud/agent-tools.nix args) // { imports = [ ]; })
      ({ config, lib, pkgs, ... }@args: (import ../modules/server/agent-tools args) // { imports = [ ]; })
      ../modules/server/metabase
      ../modules/server/synapse/mail-fetch.nix
      {
        services.metabase.user = "owner";
        services.nextcloud.agentTools = {
          url = "http://nextcloud.invalid";
          password = "unused";
        };
        services.synapse = {
          user = "owner";
          admin = { username = "owner"; password = "unused"; };
          address = "192.0.2.20";
          dnsName = "local.test";
          serverName = "local.test";
          agentTools.shellMailUser = "owner";
          bridges.postmoogle.password = "unused";
          bridges.postmoogle.dataSecret = "unused";
          bridges.postmoogle.fetch.accounts.inbox.address = "inbox@example.invalid";
        };
      }
    ];
  };
  taskServer = server.extendModules {
    modules = [ { services.nextcloud.agentTools.shellTasksUser = "owner"; } ];
  };
  both = taskServer.config;
  # The OCI pre-start removes the previous container before we check its network.
  checksNetwork = cfg: name: network:
    let steps = cfg.systemd.services."docker-${name}".serviceConfig.ExecStartPre;
    in lib.any (lib.hasSuffix "/bin/pre-start") (lib.init steps)
      && lib.hasSuffix "/bin/check-docker-network ${network} ${name}" (lib.last steps);
  postmoogle = both.systemd.services.docker-matrix-server-synapse-postmoogle;
  mjolnir = sockets:
    let
      names = lib.filter (name: builtins.hasAttr name sockets) [ "matrix-synapse-mail" "matrix-nextcloud-tasks" ];
      directory = name: if lib.elem name names then builtins.dirOf (lib.head sockets.${name}.listenStreams) else null;
      units = map (name: "${name}.socket") names;
    in {
      services.openshell.shells = [
        (import ../matrix/helpers/project-manager-shell.nix {
          inherit pkgs;
          projects = "~/Storage/Projects";
          mailSocketDir = directory "matrix-synapse-mail";
          tasksSocketDir = directory "matrix-nextcloud-tasks";
        })
      ];
      systemd.services.matrix-openshell-shell-project-manager = { after = units; requires = units; };
    };
  host = mjolnir both.systemd.sockets;
  managed = taskServer.extendModules {
    modules = [
      ../modules/server/synapse/sms.nix
      {
        services.synapse.bridges.sms.appservice = { id = "sms"; asToken = "unused"; hsToken = "unused"; };
        services.agentTools = {
          address = "127.0.0.1";
          vision = { url = "unused"; apiKey = "unused"; };
        };
        services.openshell.shells = host.services.openshell.shells;
        systemd.services.matrix-openshell-shell-project-manager =
          host.systemd.services.matrix-openshell-shell-project-manager;
      }
    ];
  };
  serverShells = shellsByName managed.config;
  serverManager = serverShells.project-manager;
  managerService = managed.config.systemd.services.matrix-openshell-shell-project-manager;
  # Exercise the optional planner separately, using a sample room.
  planning = (managed.extendModules {
    modules = [
      ({ config, lib, pkgs, ... }@args: (import ../modules/server/planner args) // { imports = [ ]; })
      {
        services.planner = {
          linkRooms = [ "!links:local.test" ];
          projectsFolder = "Projects";
        };
      }
    ];
  }).config;
  planner = (shellsByName planning).planner;
  plannerConfig = planning.services.agentTools.groups.planner.config;
  plannerService = planning.systemd.services.matrix-openshell-shell-planner;
  socket = both.systemd.sockets.matrix-synapse-mail;
  tasks = both.systemd.sockets.matrix-nextcloud-tasks;
  noTasks = config: !(config.systemd.sockets ? matrix-nextcloud-tasks)
    && !config.services.agentTools.groups.nextcloud.config.shellTasks;
  # Inspect generated files with a synthetic home, without building an image.
  files = import ../modules/server/openshell/tool-config.nix {
    inherit lib;
    pkgs = pkgs // { writeText = _: text: text; };
    home.programs.git.settings = {
      user = { name = "Reader"; email = "test@example.invalid"; signingKey = "private"; };
      credential.helper = "private";
      init.defaultBranch = "main";
    };
  };
  git = files.gitConfig false;
  skillPaths = [ "/sandbox/skills/matrix" ];
  claude = builtins.fromJSON (files.claudeSkills skillPaths);
  codexConfig = project: import ../modules/server/openshell/codex-config.nix {
    inherit project;
    pkgs = { inherit lib; formats.toml = _: { generate = _: value: value; }; };
    port = 8017;
    model = "test";
    skillDirs = skillPaths;
  };
  mail = files.notmuchConfig "/sandbox/Mail";
  invalid = errors (configure [
    login login
    { name = "bad-command"; command = [ "" ]; }
    { name = "bad-skill"; skills = [ ../modules/server/planner ]; }
    { name = "unknown-skill"; readOnlySkills = [ "missing" ]; }
    { name = "skill-overlap"; skills = [ ../matrix/skills/matrix ];
      paths = [ { source = "~/other"; target = "/sandbox/skills/matrix/scripts"; } ]; }
    (login // { name = "check-claude"; })
    (login // { name = "overlap"; paths = [
      { source = "/a"; target = "/sandbox/foo"; }
      { source = "/b"; target = "/sandbox/foo/bar"; }
    ]; })
    (login // { name = "outside"; paths = [ { source = "/a"; target = "/sandbox/../etc"; } ]; })
    (login // { name = "bad-env"; environment.OPENSHELL_GATEWAY = "other"; })
  ]);
  rejected = text: lib.any (lib.hasInfix text) invalid;
in
assert base.config.services.openshell.shells == [ ] && services base.config == { };
assert base.config.services.openshell.projectCredentials == { };
assert base.config.services.openshell.sshClipboardClients == { };
assert gateway.startLimitBurst == 3 && gateway.startLimitIntervalSec == 300;
assert gateway.serviceConfig.Restart == "on-failure" && gateway.serviceConfig.RestartSec == "5s";
assert gateway.serviceConfig.TimeoutStartSec == "15min";
assert configured.virtualisation.oci-containers.containers.matrix-server-openshell.imageFile == null;
assert configured.virtualisation.oci-containers.containers.matrix-server-openshell.pull == "never";
assert waitsFor gateway "matrix-openshell-images.service" && waitsFor gatewayImages "docker.service";
assert waitsFor setup "docker-matrix-server-openshell.service";
assert lib.elem checkUnit setup.wants && waitsFor modelCheck "matrix-server-openshell-setup.service";
assert lib.all (unit: !(lib.elem checkUnit (unit.requires ++ unit.after)))
  ([ setup legacy.systemd.services.matrix-server-t3code ] ++ lib.attrValues units);
assert modelCheck.serviceConfig.Type == "exec";
assert lib.hasSuffix "/bin/matrix-openshell-check" modelCheck.serviceConfig.ExecStart;
assert !(modelCheck.environment ? CLIPROXYAPI_API_KEY) && !(modelCheck.environment ? ANTHROPIC_AUTH_TOKEN);
assert noCheck { selfCheck = false; } && noCheck { proxyKey = lib.mkForce null; };
assert lib.length (lib.splitString "/bin/matrix-load-image " gatewayImages.script) == 5;
assert lib.all (service: service.serviceConfig.TimeoutStartSec == "30min"
  && service.serviceConfig.Type == "oneshot" && service.serviceConfig.Restart == "no"
  && service.serviceConfig.KillMode == "control-group")
  [ project gatewayImages legacy.systemd.services.matrix-server-t3code
    (imageService configured "notes") (imageService configured "worker") ];
assert lib.elem "f /run/matrix-docker.lock 0600 owner root -" configured.systemd.tmpfiles.rules;
assert project.wantedBy == [ ] && !project.restartIfChanged;
assert lib.hasSuffix "-project-shell.json" (toString legacy.lib.matrixImages.projectConfig);
assert lib.elem "multi-user.target" project.after && lib.elem "docker.service" project.after;
assert project.requires == [ "docker.service" ] && project.serviceConfig.Type == "oneshot";
assert project.unitConfig.JobTimeoutSec == "31min";
assert lib.hasInfix "TimeoutStartSec=30min" legacy.systemd.units."matrix-project-shell-image.service".text;
assert legacy.systemd.timers.matrix-project-shell-image.timerConfig.OnBootSec == "1min";
assert checksNetwork configured "matrix-server-openshell" "bridge";
assert checksNetwork both "matrix-server-metabase" "bridge";
assert checksNetwork both "matrix-server-synapse-postmoogle" "synapse-net";
assert lib.elem "docker-network-synapse-net.service" postmoogle.after;
assert lib.elem "docker-network-synapse-net.service" postmoogle.requires;
assert postmoogle.startLimitIntervalSec == 0 && postmoogle.serviceConfig.RestartSec == "30s";
assert legacy.services.openshell.sshClipboardClients == desktops;
assert lib.hasSuffix "-matrix-shell" configured.services.openshell.package.outPath;
assert errors withTools == [ ];
assert lib.hasSuffix "-matrix-shell" withTools.services.openshell.package.outPath;
assert builtins.attrNames withTools.services.openshell.projectCredentials == [ "matrix-github" "matrix-gitlab" ];
assert tools.empty.providers == [ ] && tools.empty.environment == baseEnv;
assert tools.empty.skills == [ ] && manager.skills == [ ../matrix/shell-skills/manage-inbox ];
assert errors managed.config == [ ];
assert builtins.attrNames serverShells == [ "project-manager" ];
assert !(managed.config.systemd.services ? matrix-openshell-shell-planner);
assert !(managed.config.systemd.sockets ? matrix-planner);
assert !(managed.config.services.agentTools.groups ? planner);
assert serverManager.skills == manager.skills && serverManager.providers == manager.providers;
assert serverManager.environment == manager.environment && !serverManager.network;
assert map lib.getName serverManager.packages == map lib.getName manager.packages;
assert serverManager.paths == [
  { source = "/home/owner/Storage/Projects"; target = "/sandbox/Projects"; readOnly = true; }
] ++ lib.tail manager.paths;
assert lib.all (unit: lib.elem unit managerService.requires && lib.elem unit managerService.after)
  [ "matrix-synapse-mail.socket" "matrix-nextcloud-tasks.socket" ];
assert !(lib.elem "matrix-planner.socket" managerService.requires);
assert usesImage managed.config "project-manager";
assert lib.length (builtins.head (mjolnir { }).services.openshell.shells).paths == 1;
assert (mjolnir { }).systemd.services.matrix-openshell-shell-project-manager.requires == [ ];
assert errors planning == [ ];
assert builtins.attrNames (shellsByName planning) == [ "planner" "project-manager" ];
assert lib.hasInfix "agent_server.py --config" planning.systemd.services.matrix-server-agent-tools.serviceConfig.ExecStart;
assert lib.all (name: lib.elem "matrix-${name}.socket" planning.systemd.services.matrix-server-agent-tools.requires)
  [ "synapse-mail" "nextcloud-tasks" "planner" ];
assert planning.services.agentTools.groups.planner.tools == [ ];
assert planner.name == "planner" && planner.providers == [ "codex" ] && !planner.network;
assert map lib.getName planner.packages == [ "codex" "planner" ];
assert planner.skills == [ ../matrix/shell-skills/plan-inbox ];
assert planner.paths == [
  { source = "/var/lib/matrix-planner"; target = "/sandbox/.planner"; readOnly = true; }
];
assert planning.systemd.sockets.matrix-planner.listenStreams ==
  [ "${(builtins.head planner.paths).source}/planner.sock" ];
assert plannerConfig.mailBot == "@postmoogle:local.test" && plannerConfig.mailboxes == [ "inbox@example.invalid" ];
assert plannerConfig.smsPrefix == "sms_" && plannerConfig.linkRooms == [ "!links:local.test" ];
assert plannerConfig.projectsFolder == "Projects";
assert plannerConfig.calendar == "Main" && plannerConfig.personalList == "Main" && plannerConfig.projectList == "Project";
assert planning.systemd.sockets.matrix-planner.socketConfig.SocketMode == "0600";
assert planning.systemd.sockets.matrix-planner.socketConfig.SocketUser == "owner";
assert lib.hasInfix "Service=matrix-server-agent-tools.service" planning.systemd.units."matrix-planner.socket".text;
assert lib.elem "matrix-planner.socket" plannerService.requires;
assert usesImage planning "planner";
assert rejected "'bad-skill'";
assert rejected "'unknown-skill'";
assert rejected "'skill-overlap'";
assert (codexConfig false).sandbox_workspace_write.writable_roots == skillPaths;
assert lib.all (project: (codexConfig project).tui == shared.tui) [ true false ];
assert !shared.features.tui_workspace;
assert lib.all (project: (codexConfig project).features == shared.features // { daemon_auto_start = false; })
  [ true false ];
assert lib.hasInfix "claude-defaults.toml" desktop.config.home.activation.codexSettings;
assert lib.elem "export VISUAL=${lib.getExe pkgs.neovim}" launcher;
assert lib.elem ''exec ${lib.getExe codex} "$@"'' launcher;
assert lib.hasInfix "exec /test/codex/bin/codex --no-daemon" codexDirect;
assert lib.hasInfix ''model_provider="openai"'' codexDirect;
assert lib.hasInfix ''model="gpt-'' codexDirect;
assert lib.hasInfix "unset CLIPROXYAPI_API_KEY" codexDirect;
assert lib.hasInfix ''"forceLoginMethod":"claudeai"'' claudeDirect;
assert lib.all (key: lib.hasInfix ''"${key}":""'' claudeDirect)
  [ "ANTHROPIC_BASE_URL" "ANTHROPIC_AUTH_TOKEN" "ANTHROPIC_API_KEY" "apiKeyHelper" ];
assert lib.all (text: lib.hasSuffix ''"$@"'' (lib.trim text)) [ codexDirect claudeDirect ];
assert desktop.options.programs.codex.cliproxyapi.model.default == withTools.services.openshell.codexModel;
assert shared.tui.vim_mode_default;
assert shared.tui.keymap.global.clear_terminal == [ ];
assert shared.tui.keymap.global.open_agents == [ "f6" ];
assert shared.tui.keymap.chat.edit_queued_message == [ "alt-enter" "alt-up" ];
assert shared.tui.keymap.chat.increase_reasoning_effort == [ "shift-k" "ctrl-x =" "ctrl-x ctrl-=" ];
assert shared.tui.keymap.chat.decrease_reasoning_effort == [ "shift-j" "ctrl-x minus" "ctrl-x ctrl-minus" "ctrl-x ctrl-_" ];
assert lib.elem "ctrl-g" shared.tui.keymap.global.open_external_editor;
assert shared.tui.keymap.composer.history_search_previous == [ "ctrl-r" ];
assert shared.tui.keymap.vim_normal.undo == [ "u" ];
assert shared.tui.keymap.vim_normal.redo == [ "ctrl-r" ];
assert tools.draft.environment.VISUAL == "nvim";
assert !((codexConfig false) ? model_reasoning_effort);
assert (codexConfig true).model_reasoning_effort == "max";
assert (codexConfig false).model_providers.cliproxyapi.model_catalog_url == "http://host.openshell.internal:8017/v1/models";
assert claude.permissions == {
  additionalDirectories = skillPaths;
  allow = [ "Read(//sandbox/skills/matrix/**)" "Edit(//sandbox/skills/matrix/**)" ];
};
assert files.skillState "/home/owner" "/nix/store/abc-source/matrix/skills" ==
  files.skillState "/home/owner" "/nix/store/def-source/matrix/skills";
assert files.skillState "/home/owner" ../matrix/skills != files.skillState "/home/owner" ../matrix/shell-skills;
assert lib.hasInfix "runuser -u owner" toolUnits.matrix-openshell-shell-both.preStart;
assert lib.hasInfix "openshell-both.json" toolUnits.matrix-openshell-shell-both.serviceConfig.ExecStart;
assert tools.editors.environment == baseEnv // { EDITOR = "vim"; VISUAL = "nvim"; };
assert tools.editors.providers == [ ];
assert tools.draft.agentHomes == [ "codex" ] && tools.draft.paths == [ ];
assert lib.all (shell: shell.agentHomes == [ ])
  [ notes tools.custom tools.shared tools.custom-claude tools.partial ];
assert tools.public.providers == [ ] && !(tools.public.environment ? GITLAB_HOST);
assert tools.github.providers == [ "matrix-github" "example" ];
assert tools.github.environment == baseEnv // { GH_NO_UPDATE_NOTIFIER = "1"; };
assert manager.providers == [ "matrix-github" "matrix-gitlab" "codex" ] && !manager.network;
assert map lib.getName manager.packages == [ "git" "gh" "glab" "codex" "matrix-shell-client" ];
assert lib.hasInfix "matrix tasks list" manager.agentInstructions && tools.empty.agentInstructions == "";
assert lib.elem withTools.services.openshell.codexPackage manager.packages;
assert withTools.services.openshell.codexPackage == codex;
assert nixpkgs-unstable == null || lib.versionAtLeast codex.version "0.180.0";
assert manager.environment == baseEnv // {
  CODEX_HOME = "/sandbox/.codex";
  VISUAL = toString (import ../modules/server/openshell/tool-config.nix { inherit pkgs lib; home = {}; }).codexEditor;
  GH_NO_UPDATE_NOTIFIER = "1";
  GITLAB_HOST = "gitlab.com";
  GIT_CONFIG_SYSTEM = "/etc/gitconfig";
  GIT_OPTIONAL_LOCKS = "0";
  LANG = "C.UTF-8";
};
assert manager.paths == [
  { source = "/home/owner/Projects"; target = "/sandbox/Projects"; readOnly = true; }
  { source = "/var/lib/matrix-synapse-mail"; target = "/sandbox/.synapse"; readOnly = true; }
  { source = "/var/lib/matrix-nextcloud-tasks"; target = "/sandbox/.nextcloud"; readOnly = true; }
];
assert socket.listenStreams == [ "${(builtins.elemAt serverManager.paths 1).source}/mail.sock" ];
assert socket.socketConfig.Symlinks == "/run/matrix-synapse-mail.sock";
assert lib.hasInfix "Symlinks=/run/matrix-synapse-mail.sock" planning.systemd.units."matrix-synapse-mail.socket".text;
assert socket.socketConfig.SocketUser == "owner" && socket.socketConfig.SocketMode == "0600";
assert socket.socketConfig.Service == "matrix-server-agent-tools.service";
assert lib.elem "matrix-synapse-mail.socket" both.systemd.services.matrix-server-agent-tools.requires;
assert both.services.agentTools.groups.chat.config.shellMail == {
  bot = "@postmoogle:local.test"; mailboxes = [ "inbox@example.invalid" ];
};
assert tasks.listenStreams == [ "${(builtins.elemAt serverManager.paths 2).source}/tasks.sock" ];
assert tasks.socketConfig.Symlinks == "/run/matrix-nextcloud-tasks.sock";
assert lib.hasInfix "Symlinks=/run/matrix-nextcloud-tasks.sock" planning.systemd.units."matrix-nextcloud-tasks.socket".text;
assert tasks.socketConfig.SocketUser == "owner" && tasks.socketConfig.SocketMode == "0600";
assert tasks.socketConfig.Service == "matrix-server-agent-tools.service";
assert lib.elem "matrix-nextcloud-tasks.socket" both.systemd.services.matrix-server-agent-tools.requires;
assert both.services.agentTools.groups.nextcloud.config.shellTasks;
assert noTasks server.config;
assert noTasks (taskServer.extendModules { modules = [ { services.agentTools.tools.tasks = false; } ]; }).config;
assert noTasks (taskServer.extendModules { modules = [ { services.nextcloud.agentTools.tools.tasks = false; } ]; }).config;
assert lib.hasInfix "project-manager)" hostPm && lib.hasInfix "/local/bin/matrix-shell exec" hostPm;
assert laptop.services.t3code.skillPool == ../matrix/skills && !(lib.hasInfix "skill)" hostPm);
assert lib.all (name: lib.elem name android.packages && lib.isDerivation pkgs.${name}) androidOnly;
assert !lib.any (name: lib.hasInfix "-${name}-" sandboxPmc) androidOnly;
assert lib.hasInfix ''PM_CONFIG_SHELL="/local/bin/matrix-shell"'' hostPm;
assert !(lib.hasInfix "|config)" hostPm);
assert !(lib.hasInfix "/local/bin/matrix-shell" sandboxPm);
assert lib.all (usesImage withTools) [ "editors" "custom" "shared" "project-manager" ];
assert toolUnits.matrix-openshell-shell-project-manager.serviceConfig.Restart == "on-failure";
assert lib.hasInfix "Reader" git && lib.hasInfix "main" git && !(lib.hasInfix "private" git);
assert lib.all (file: lib.hasInfix "relativenumber" file && lib.hasInfix "<C-d>zz" file)
  [ files.nvimConfig files.vimConfig ];
assert lib.all (part: lib.hasInfix part files.nvimConfig) [ "darcula-solid" "osc52" "auto-pairs.lua" ];
assert !(lib.hasInfix "delta" git) && lib.hasInfix "delta" (files.gitConfig true);
assert lib.hasInfix "mail_root=/sandbox/Mail" mail && lib.hasInfix "synchronize_flags=false" mail;
assert lib.hasInfix "path=/sandbox/.local/" mail && lib.hasInfix "notmuch new --quiet" files.notmuchLauncher;
assert errors configured == [ ];
assert notes.packages == [ ] && notes.paths == [ ] && notes.environment == baseEnv;
assert notes.command == [ ] && notes.providers == [ ] && !notes.network;
assert worker.environment.DATA == "/sandbox/data" && worker.network;
assert worker.paths == [ { source = "/home/owner/My data"; target = "/sandbox/data"; readOnly = true; } ];
assert builtins.attrNames units == [ "matrix-openshell-shell-notes" "matrix-openshell-shell-worker" ];
assert lib.hasPrefix "localhost/matrix-openshell-sandbox:" configured.lib.matrixImages.sandbox;
assert builtins.length configured.lib.matrixImages.shells == 2;
assert lib.all (name: lib.any (ref: lib.hasInfix ref (imageService configured name).serviceConfig.ExecStart)
  configured.lib.matrixImages.shells) [ "notes" "worker" ];
assert lib.all (unit: lib.elem "multi-user.target" unit.wantedBy
  && lib.elem "matrix-server-openshell-setup.service" unit.after
  && lib.elem "matrix-server-openshell-setup.service" unit.requires
  && lib.hasSuffix " start" unit.serviceConfig.ExecStart
  && lib.hasSuffix " stop" unit.serviceConfig.ExecStop) (builtins.attrValues units);
assert lib.all (usesImage configured) [ "notes" "worker" ];
assert units.matrix-openshell-shell-notes.unitConfig.RequiresMountsFor == [ ];
assert units.matrix-openshell-shell-worker.unitConfig.RequiresMountsFor == [ ''"/home/owner/My data"'' ];
assert lib.all rejected [ "unique name" "'bad-command'" "'check-claude'" "'overlap'" "'outside'" "'bad-env'" ];
true
