# t3code — T3 Code, the control plane for coding agents, in an OpenShell sandbox on this machine.
#
# T3 Code (t3.codes) drives Claude Code and Codex from one interface: the
# desktop app, the phone app or a browser, all showing the same threads. Its
# server and its agents run in one locked-down OpenShell sandbox here.
#
# How it works:
#   1. While NixOS builds: a sandbox image with T3 Code's server (nixos-
#      unstable's, without its desktop app), Claude Code, Codex (OpenShell's
#      build and settings: modules/server/openshell), git and everyday
#      command-line tools.
#   2. matrix-server-t3code, after OpenShell's setup: one long-lived sandbox,
#      `sandboxName`, running `t3 serve` with OpenShell's providers "claude"
#      and "codex": Claude Code and Codex reach the subscriptions only
#      through CLIProxyAPI (the Claude one, and the ChatGPT login of its web
#      panel), and hold a stand-in key, never a token. A sandbox the gateway
#      left in Error (a shutdown that stopped it halfway) is stopped and
#      started again, or made again when that fails.
#   3. T3 Code's state, the projects (T3's projects/ folder), and Claude
#      Code's and Codex's own history are on the Docker volume `volume`, so a
#      new image (the sandbox is made again) keeps every thread.
#   4. matrix-server-t3code-forward forwards this machine's tailnet address
#      (`address`), port `port`, into the sandbox: http://<this machine>:<port>
#      on the tailnet. Nothing answers on the home network.
#   5. Each device pairs once: `matrix vault create-key t3` (on this machine
#      or any with the openshell command) makes a one-time link, prints it
#      with a QR code and puts it into the vault as key-server-t3code-pairing, to open
#      on the device: the desktop app, the phone app or a browser.
#   6. T3 and project tools use the owning host's HTTP and SOCKS proxy.
#      Subscription and tool sign-ins still go through OpenShell.
#
# Use it:      import it in a host: imports = [ …/modules/server/t3code ];
#              (it brings openshell, which needs a CLIProxyAPI endpoint)
#              projectHosts also enables on-demand, independent T3 environments
#              for pm shell. Each one runs on the machine that owns its files.
# Settings:    address, this machine's Tailscale address, in the host file; none in the vault: Claude
#              Code and Codex go through CLIProxyAPI's key, which OpenShell's providers hold.
#
# In T3 Code: pick Claude or Codex (and its model, the GPT ones and claude-*) for a new
# thread. Codex's "Full access" mode is the one sure to work in the sandbox (see
# modules/server/openshell/codex-config.nix); the sandbox itself still holds it in.
{ config, pkgs, pkgs-unstable, lib, inputs, ... }:
let
  cfg = config.services.t3code;
  os = config.services.openshell;
  network = config.lib.openshellNetwork;
  loadImage = import ../openshell/load-image.nix { inherit pkgs; docker = config.virtualisation.docker.package; };
  gateway = config.networking.hostName;   # the gateway's name in every openshell (modules/server/openshell)
  cli = pkgs.callPackage ../../system/apps/openshell/package.nix { };   # the `openshell` command

  # T3 Code's server, without the desktop app (its Electron would only weigh the image down):
  # the server and the packages it reaches (prune-node-modules.py: 1 GiB instead of 2.1, the
  # rest is the desktop app's, the phone app's and the build tools'), started with the
  # Node.js the package was built for.
  t3 = pkgs-unstable.t3code;
  unwrapped = t3.unwrapped;
  server = project: pkgs.runCommand "t3code-server-${unwrapped.version}" {
    nativeBuildInputs = [ pkgs.makeBinaryWrapper pkgs.python3 ];
  } ''
    mkdir -p $out/libexec/t3code/apps $out/bin
    cp -r ${unwrapped}/libexec/t3code/node_modules $out/libexec/t3code/
    cp -r ${unwrapped}/libexec/t3code/apps/server $out/libexec/t3code/apps/
    chmod -R u+w $out/libexec
    python3 ${./prune-node-modules.py} $out/libexec/t3code
    ${lib.optionalString (!project && portal) ''
      python3 ${./patch_client.py} $out/libexec/t3code/apps/server/dist/client/assets ${./project_picker.js}
    ''}
    makeWrapper ${pkgs-unstable.nodejs_26}/bin/node $out/bin/t3 \
      --add-flags $out/libexec/t3code/apps/server/dist/bin.mjs
  '';
  # Its native resource monitor (optional; T3 Code shows "degraded" without it): the same
  # build nixpkgs makes for the package, so it comes from the binary cache.
  resourceMonitor = pkgs-unstable.callPackage
    "${inputs.nixpkgs-unstable}/pkgs/by-name/t3/t3code/resource-monitor.nix" { t3code-unwrapped = unwrapped; };

  # The settings this module insists on, merged into T3 Code's own at every start: Codex as
  # installed in the image (not T3's own download and ChatGPT login), its home on the volume;
  # no update checks and no browser for agents.
  wantedSettings = pkgs.writeText "t3code-settings.json" (builtins.toJSON {
    defaultThreadEnvMode = "local";
    enableProviderUpdateChecks = false;
    enableAgentBrowserAccess = false;
    providerInstances.codex = {
      driver = "codex";
      enabled = true;
      config = {
        setupMode = "existing";
        binaryPath = "codex";
        homePath = codexHome;
      };
    };
  });

  # Codex's own folder (its sessions, which T3 Code resumes), on the volume; CODEX_HOME.
  codexHome = "${cfg.dataPath}/codex";

  # Codex's settings in the image, the same file as OpenShell's sandboxes have.
  codexConfig = project: import ../openshell/codex-config.nix {
    inherit project pkgs;
    skillDirs = lib.optional project "/sandbox/skills";
    port = os.proxyPort;
    model = os.codexModel;
  };

  # The providers the sandbox gets (modules/server/openshell makes them).
  providers = [ "claude" "codex" ];

  start = project: pkgs.writeShellApplication {
    name = "t3-start";
    runtimeInputs = [ (server project) pkgs.jq pkgs.coreutils ];
    text = ''
      ${network.networkExports project}
      port=${toString cfg.port}
      wanted=${wantedSettings}
    '' + lib.optionalString (!project) ''
      # Project shells get the host's rules. The main T3 server has its own homes.
      ${pkgs.python3}/bin/python3 -I ${../../home-manager/apps/codex/merge-instructions.py} \
        ${../../../matrix/home/project-manager/agent-workflow.md} \
        "$CLAUDE_CONFIG_DIR/CLAUDE.md" "$CODEX_HOME/AGENTS.md"
    '' + lib.optionalString project ''
      port="''${1:?missing T3 port}"
      # With the host share removed the project is an empty private directory.
      mkdir -p "''${PROJECT_WORKDIR:?}"
      cd "''${PROJECT_WORKDIR:?}"
      ${network.startJavaProxy}
    '' + import ./start-script.nix { };
  };

  # What a sandbox made from this image may touch: OpenShell's default with /nix/store (every
  # program here lives there), the volume, and the pseudo-terminals T3 Code's terminals open.
  # The proxy and the providers have separate endpoints.
  filesystem = project: {
    read_only = [ "/bin" "/usr" "/lib" "/etc" "/proc" "/dev/urandom" "/var/log" "/nix/store" "/project-tools" ];
    read_write = [ "/tmp" "/dev/null" "/dev/pts" "/dev/ptmx" cfg.dataPath ]
      ++ lib.optional project "/sandbox/skills";
  };
  shellPolicy = { project ? true, online ? true, sharedMemory ? false }:
    let paths = filesystem project;
    in pkgs.writeText "t3code-policy.yaml" (builtins.toJSON {
      version = 1;
      filesystem_policy = paths // {
        include_workdir = true;
        read_write = paths.read_write ++ lib.optional sharedMemory "/dev/shm";
      };
      landlock.compatibility = "best_effort";
      network_policies = lib.optionalAttrs online { matrix_network = network.networkRule; };
    });

  projects = cfg.projectHosts != [ ];
  portal = projects && cfg.primary;
  home = config.home-manager.users.${os.user};
  manager = home.services.project-manager;
  projectRoot = manager.projectsRoot;
  tools = import ../openshell/tool-config.nix { inherit pkgs lib home; };
  skillState = tools.skillState config.users.users.${os.user}.home;
  gitConfig = tools.gitConfig true;
  projectNix = pkgs.replaceVars ./project-nix.conf { inherit (cfg) dataPath; };
  inherit (tools) tmuxConfig codexMerge;
  # These programs launch T3, initialise its state, and probe its local port.
  requiredPackages = {
    inherit (pkgs) coreutils curl jq;
    bash-interactive = pkgs.bashInteractive;
    hostnamectl = projectHostname;
    t3 = server true;
  };
  # Use the same names and derivations for the list, the initial image and
  # custom images. The Python environment is one package.
  defaultPackages = builtins.removeAttrs (lib.listToAttrs
    (map (pkg: lib.nameValuePair (lib.getName pkg) pkg)
      (os.sandboxPackages ++ (lib.remove pkgs.python3 cfg.packages) ++ manager.sandboxPackages)))
    (builtins.attrNames requiredPackages) // {
    inherit (pkgs)
      openjdk gradle kotlin flutter
      git-lfs glab delta gnupg rsync sshpass openssl
      binutils cmake ninja pkg-config go rustc cargo
      nix shellcheck web-ext
      imagemagick ffmpeg zip zstd file fzf tmux neovim vim util-linux
      netcat-openbsd dnsutils libargon2 openvpn passt firefox qutebrowser;
    "stdenv.cc" = pkgs.stdenv.cc;
    claude = os.claudePackage;
    codex = os.codexPackage;
    python3 = pkgs.python3.withPackages (ps: with ps; [
      pip pillow numpy scipy cryptography dnspython requests pyyaml
    ]);
  };
  # Only old, running images need launchers in the sandbox's writable home.
  providerBin = "/sandbox/.config/matrix-network/bin";
  providerLaunchers = tools.providerLaunchers os.projectCredentials;
  projectEnv = agentEnv ++ [
    "LANG=C.UTF-8"
    "PATH=/bin:/usr/bin:/project-tools/bin"
    "GIT_CONFIG_SYSTEM=/etc/gitconfig"
    "GH_NO_UPDATE_NOTIFIER=1"
    "NIX_CONFIG=experimental-features = ${lib.concatStringsSep " " config.nix.settings.experimental-features}"
    "NIX_PATH=nixpkgs=/etc/nixpkgs"
    "JAVA_HOME=${pkgs.openjdk.home}"
    "GRADLE_USER_HOME=${cfg.dataPath}/gradle"
    "NIX_LD=${pkgs.stdenv.cc.bintools.dynamicLinker}"
    "NIX_LD_LIBRARY_PATH=${lib.makeLibraryPath [ pkgs.stdenv.cc.cc pkgs.zlib ]}"
  ];
  # OpenShell exec sessions do not inherit the main process's image
  # environment. Both must use the same agent homes and proxy.
  agentEnv = network.networkEnv ++ [
    # T3 Code's state and projects, and Claude Code's and Codex's own
    # (their sessions, which T3 Code resumes), on the volume.
    "T3CODE_HOME=${cfg.dataPath}/t3"
    "CLAUDE_CONFIG_DIR=${cfg.dataPath}/claude"
    "CODEX_HOME=${codexHome}"
    "T3CODE_ENVIRONMENT_LABEL=${config.networking.hostName}"
    "T3CODE_TELEMETRY_ENABLED=false"
    "T3CODE_PORT_DISCOVERY=0"
    "T3CODE_SERVER_BROWSER_SANDBOX=0"
    "T3CODE_RESOURCE_MONITOR_PATH=${lib.getExe resourceMonitor}"
    # Claude through CLIProxyAPI; the provider fills in ANTHROPIC_AUTH_TOKEN
    # (a stand-in in here). An empty API key, as T3 Code asks of routers.
    # Codex: /etc/codex/config.toml, and the provider's CLIPROXYAPI_API_KEY.
    "ANTHROPIC_BASE_URL=http://host.openshell.internal:${toString os.proxyPort}"
    "ANTHROPIC_API_KEY="
    "DISABLE_TELEMETRY=1"
    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
    "ENABLE_CLAUDEAI_MCP_SERVERS=false"
  ];
  # T3 0.1.8 asks hostnamectl for its environment label on Linux.
  projectHostname = pkgs.writeShellScriptBin "hostnamectl" ''
    [ "''${1:-}" = --pretty ] || exit 1
    printf '%s\n' "$PROJECT_LABEL"
  '';
  imageEnv = [
    "HOME=/sandbox"
    "USER=sandbox"
    "SHELL=/bin/bash"
    "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
  ];
  # Keep the original T3 volume at uid 1000. A project sandbox needs its
  # host owner's uid for live edits (1001 on mjolnir) and Git worktrees
  # need the absolute host path stored in their .git file.
  imageArgs = project: let
    uid = config.users.users.${os.user}.uid;
    owner = if project && uid != null then toString uid else "1000";
  in {
    name = "localhost/matrix-t3code${lib.optionalString project "-project"}";
    contents = [
      pkgs.dockerTools.binSh
      pkgs.dockerTools.usrBinEnv
      pkgs.dockerTools.caCertificates
      (pkgs.dockerTools.fakeNss.override {
        extraPasswdLines = [ "sandbox:x:${owner}:1000:sandbox:/sandbox:/bin/bash" ];
        extraGroupLines = [ "sandbox:x:1000:" ];
      })
      (start project)
    ] ++ (if project then builtins.attrValues requiredPackages else
      [ (server false) os.claudePackage os.codexPackage ] ++ os.sandboxPackages ++ cfg.packages);
    extraCommands = ''
      mkdir -p project-tools etc/openshell etc/codex tmp sandbox ${lib.removePrefix "/" cfg.dataPath}
      cp ${shellPolicy { inherit project; }} etc/openshell/policy.yaml
      cp ${codexConfig project} etc/codex/config.toml
      ${network.networkSetup project}
      # OpenShell reads the users through Docker's file copy, which hands
      # over a link as a link: real files instead of links into /nix/store.
      for file in passwd group; do
        cp --remove-destination "$(readlink -f etc/$file)" etc/$file
      done
      chmod 1777 tmp
      ${lib.optionalString project ''
        mkdir -p sandbox/skills
        # Give checks that import <nixpkgs> the image's pinned public source.
        # The host's channels, store and daemon stay private.
        ln -s ${pkgs.path} etc/nixpkgs
        install -Dm644 ${projectNix} etc/nix/nix.conf
        install -Dm644 ${tools.claudeSkills [ "/sandbox/skills" ]} etc/claude-code/managed-settings.json
        cp ${gitConfig} etc/gitconfig
        ${tools.installLaunchers providerLaunchers}
        mkdir -p sandbox/.config/tmux sandbox/.config/nvim sandbox/.config/glab-cli
        cp ${tmuxConfig} sandbox/.config/tmux/tmux.conf
        cp ${tools.nvimConfig} sandbox/.config/nvim/init.lua
        cp ${tools.vimConfig} sandbox/.vimrc
        cp ${tools.glabConfig} sandbox/.config/glab-cli/config.yml
        chmod 600 sandbox/.config/glab-cli/config.yml
        mkdir -p sandbox/Projects ${lib.escapeShellArg (builtins.dirOf (lib.removePrefix "/" projectRoot))}
        ln -s /sandbox/Projects ${lib.escapeShellArg (lib.removePrefix "/" projectRoot)}
        # Android SDK executables use the usual Linux interpreter path.
        mkdir -p lib64
        ln -s ${pkgs.nix-ld}/libexec/nix-ld lib64/ld-linux-x86-64.so.2
        # Keep the monitor in the image even though the launcher now
        # supplies T3CODE_RESOURCE_MONITOR_PATH at creation time.
        ln -s ${lib.getExe resourceMonitor} etc/openshell/resource-monitor
      ''}
    '';
    fakeRootCommands = ''
      chown -R ${owner}:1000 sandbox
    '';
    config = {
      User = "${owner}:1000";
      WorkingDir = "/sandbox";
      Cmd = [ "/bin/t3-start" ];
      # The owner sends the effective project environment to both create
      # and exec. A removed default must not leak back in through image ENV.
      Env = imageEnv ++ [ "PATH=/bin:/usr/bin" ]
        ++ lib.optionals (!project) ([ "LANG=C.UTF-8" "VISUAL=${tools.codexEditor}" ] ++ agentEnv);
    };
  };
  image = pkgs.dockerTools.streamLayeredImage (imageArgs false);
  projectPackages = import ./project-packages.nix {
    inherit pkgs defaultPackages;
    docker = config.virtualisation.docker.package;
    base = imageArgs true;
  };
  projectImage = projectPackages.image;
  prepareProjectImage = pkgs.writeShellScript "prepare-project-image" ''
    exec ${loadImage.stream projectImage}
  '';
  buildService = pkgs.writeShellApplication {
    name = "matrix-project-builds";
    runtimeInputs = [ pkgs.systemd ];
    text = ''
      exec ${pkgs.python3}/bin/python3 -I ${./build_scope.py} "$@"
    '';
  };
  projectConfig = pkgs.writeText "project-shell.json" (builtins.toJSON {
    inherit gateway projectRoot tmuxConfig codexMerge providerBin providerLaunchers;
    inherit (network) networkRule networkKeys;
    inherit imageEnv;
    filesystem = filesystem true;
    sharedMemoryPolicy = shellPolicy { sharedMemory = true; };
    offlinePolicy = shellPolicy { online = false; };
    offlineSharedMemoryPolicy = shellPolicy { online = false; sharedMemory = true; };
    packageBuilder = lib.getExe projectPackages.builder;
    prepareImage = prepareProjectImage;
    buildService = lib.getExe buildService;
    defaultPackages = builtins.attrNames defaultPackages;
    requiredPackages = builtins.attrNames requiredPackages;
    providerPackages = lib.mapAttrs (_: spec: spec.binary) os.projectCredentials;
    projectProviders = providers ++ builtins.attrNames os.projectCredentials;
    gitlabHost = home.programs.glab.host;
    # The host already manages terminal sessions. OpenShell uses its current pane.
    persistentTerminals = false;
    t3Web = "http://${config.programs.openshell.serverDnsName}:${toString config.programs.openshell.t3code.port}";
    agentEnv = projectEnv;
    inherit (cfg) projectHosts projectSkills skillPool skillSettings address dataPath cpu;
    skillState = if cfg.skillPool == null then null else skillState cfg.skillPool;
    commonSkillState = skillState "${projectRoot}/Common/skills";
    syncSkills = import ./sync-skills.nix;
    inherit (os) dnsName sshClipboardClients;
    image = "${projectImage.imageName}:${projectImage.imageTag}";
  });
  launcher = pkgs.runCommand "project-shell" { } ''
    mkdir "$out"
    cp ${./project_shell.py} "$out/project_shell.py"
    cp ${../openshell/docker_images.py} "$out/docker_images.py"
    cp ${../openshell/codex_preferences.py} "$out/codex_preferences.py"
    cp ${../openshell/shell_skills.py} "$out/shell_skills.py"
    cp ${./shell_access.py} "$out/shell_access.py"
    cp ${../openshell/shell_clipboard.py} "$out/shell_clipboard.py"
  '';
  projectShell = pkgs.writeShellApplication {
    name = "matrix-project-shell";
    runtimeInputs = [ cli pkgs.openssh pkgs.systemd pkgs.fzf pkgs.curl pkgs.xdg-utils
      pkgs.bindfs pkgs.wl-clipboard pkgs.tmux config.virtualisation.docker.package ];
    text = ''
      export PATH="$PATH:/etc/profiles/per-user/${os.user}/bin:/run/current-system/sw/bin"
      exec ${pkgs.python3}/bin/python3 ${launcher}/project_shell.py ${projectConfig} "$@"
    '';
  };
  imageRef = "${image.imageName}:${image.imageTag}";

  driverConfig = builtins.toJSON {
    docker.mounts = [ { type = "volume"; source = cfg.volume; target = cfg.dataPath; read_only = false; } ];
  };

  setupScript = pkgs.writeShellApplication {
    name = "matrix-t3code-setup";
    runtimeInputs = [ cli pkgs.jq pkgs.coreutils config.virtualisation.docker.package ];
    text = ''
      gateway=${lib.escapeShellArg gateway}
      state_dir=${lib.escapeShellArg "${os.dataPath}/cli"}
      name=${lib.escapeShellArg cfg.sandboxName}
      image_ref=${lib.escapeShellArg imageRef}
      ${loadImage.stream image}
      volume=${lib.escapeShellArg cfg.volume}
      port=${toString cfg.port}
      cpu=${lib.escapeShellArg cfg.cpu}
      memory=${lib.escapeShellArg cfg.memory}
      providers=(${lib.escapeShellArgs providers})
      driver_config=${lib.escapeShellArg driverConfig}
      recreate_key=${builtins.hashString "sha256" (lib.concatStringsSep "|" ([ imageRef (toString cfg.port) cfg.cpu cfg.memory driverConfig ] ++ providers))}
    '' + import ./setup-script.nix { };
  };

  forwardAddress = if portal then "127.0.0.1" else cfg.address;
in
{
  imports = [
    ../openshell
    (lib.mkAliasOptionModule [ "services" "t3code" "sshClipboardClients" ]
      [ "services" "openshell" "sshClipboardClients" ])
  ];

  options.services.t3code = {
    primary = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Run the original shared T3 server in addition to any project environments.";
    };
    projectHosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Machines offered by pm shell. Include this host to enable local project sandboxes.";
    };
    projectSkills = lib.mkOption {
      type = lib.types.attrsOf (lib.types.listOf (lib.types.strMatching "[a-z0-9]+(-[a-z0-9]+)*"));
      default = { };
      example = { Example = [ "android" ]; };
      description = ''
        Skills to attach to every branch of a project by folder name.
        These apply alongside the owner's choices in pm shell skill.
      '';
    };
    skillPool = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Folder of public skills to offer in pm shell skill.
        Each skill has its own folder with a SKILL.md file. Nix packages this
        directory. The picker also reads Common/skills under the projects root.
      '';
    };
    skillSettings = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = {
          packages = lib.mkOption {
            type = lib.types.listOf (lib.types.strMatching "[a-zA-Z0-9_][a-zA-Z0-9_+-]*([.][a-zA-Z0-9_][a-zA-Z0-9_+-]*)*");
            default = [ ];
            description = "Package names accepted by pm shell package add.";
          };
          environment = lib.mkOption {
            type = lib.types.attrsOf lib.types.str;
            default = { };
            description = "Non-secret defaults for pm shell env.";
          };
          paths = lib.mkOption {
            type = lib.types.listOf (lib.types.submodule {
              options = {
                source = lib.mkOption {
                  type = lib.types.nonEmptyStr;
                  description = "Host path, absolute or starting with ~/ for the shell owner.";
                };
                target = lib.mkOption {
                  type = lib.types.nonEmptyStr;
                  description = "Mount location under /sandbox.";
                };
                mode = lib.mkOption {
                  type = lib.types.enum [ "r" "rx" "rw" "rwx" ];
                  default = "r";
                  description = "Access to existing host files and directories.";
                };
              };
            });
            default = [ ];
            description = "Host shares to mount when present.";
          };
          adb = lib.mkEnableOption "the host ADB connection when online";
          builds = lib.mkEnableOption "device and system builds through pmc";
        };
      });
      default = { };
      description = ''
        Project shell defaults for each selected skill by name.
        Only this host configuration can associate access with a skill.
        The editable skill and the project never supply permissions.
      '';
    };
    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = "This machine's Tailscale address, where T3 Code answers on the tailnet. Set it in the host file (from the vault).";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 3773;
      description = ''
        Port T3 Code answers on, on this machine's tailnet address.

        The same port inside the sandbox (OpenShell's forward keeps it).
      '';
    };

    sandboxName = lib.mkOption {
      type = lib.types.str;
      default = "t3";
      description = "Name of the OpenShell sandbox T3 Code runs in (openshell sandbox connect <name>).";
    };

    volume = lib.mkOption {
      type = lib.types.str;
      default = "matrix-t3code";
      description = ''
        Docker volume with T3 Code's state, the projects and Claude Code's and Codex's history.

        Kept when the sandbox is made again; `docker volume rm` it to start
        over.
      '';
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/sandbox/data";
      description = "Where the volume is inside the sandbox (T3CODE_HOME is its t3/ folder).";
    };

    cpu = lib.mkOption {
      type = lib.types.str;
      default = "4";
      description = "CPUs the sandbox may use (OpenShell's --cpu: 2, 500m, …).";
    };

    memory = lib.mkOption {
      type = lib.types.str;
      default = "8Gi";
      description = "Memory the sandbox may use (OpenShell's --memory: 4Gi, 512Mi, …).";
    };

    packages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = with pkgs; [ openssh gh nodejs python3 gnumake ];
      defaultText = lib.literalExpression "with pkgs; [ openssh gh nodejs python3 gnumake ]";
      description = ''
        Programs in T3 Code's image besides openshell.sandboxPackages.

        What projects need to build and test (compilers, package managers).
        Proxy-aware tools can download through the host.
      '';
    };
  };

  config = lib.mkMerge [ {
    lib.matrixImages.t3code = lib.optional cfg.primary imageRef;
    lib.matrixImages.projectConfig = if projects then projectConfig else null;
    services.openshell.allowDriverConfig = true;   # the volume
    services.openshell.projectVolumes = projects;
    services.openshell.projectCredentials = lib.mkIf projects tools.credentials;
    assertions = [ {
      assertion = !projects || builtins.elem gateway cfg.projectHosts;
      message = "services.t3code.projectHosts must include this gateway.";
    } {
      assertion = !projects || !(lib.hasPrefix "/sandbox/skills/" "${cfg.dataPath}/"
        || lib.hasPrefix "${cfg.dataPath}/" "/sandbox/skills/");
      message = "Keep services.t3code.dataPath separate from /sandbox/skills.";
    } ];
    environment.systemPackages = lib.optional projects projectShell;
    # Only project sessions use this image. Warm it at boot outside the
    # activation transaction. Matrix also checks it after a successful
    # switch, and the launcher can prepare it on demand under the same lock.
    systemd.timers.matrix-project-shell-image = lib.mkIf projects {
      wantedBy = [ "timers.target" ];
      timerConfig.OnBootSec = "1min";
    };
    systemd.services.matrix-project-shell-image = lib.mkIf projects {
      description = "Load the OpenShell image for local project sessions";
      restartIfChanged = false;
      after = [ "docker.service" "multi-user.target" ];
      requires = [ "docker.service" ];
      # Also bound the time a start job can wait for its dependencies.
      unitConfig.JobTimeoutSec = "31min";
      serviceConfig = loadImage.serviceConfig // {
        ExecStart = "${prepareProjectImage}";
      };
    };

    # The pairing links (`matrix vault create-key t3`, modules/system/apps/openshell) name this sandbox and port.
    programs.openshell.t3code = { sandbox = cfg.sandboxName; port = cfg.port; };

    systemd.services."matrix-server-t3code" = lib.mkIf cfg.primary {
      description = "T3 Code in its OpenShell sandbox";
      wantedBy = [ "multi-user.target" ];
      after = [ "matrix-server-openshell-setup.service" ];
      requires = [ "matrix-server-openshell-setup.service" ];
      serviceConfig = loadImage.serviceConfig // {
        RemainAfterExit = true;
        SyslogIdentifier = "matrix-t3code";
        ExecStart = lib.getExe setupScript;
      };
    };

    # The forward: this machine's tailnet address into the sandbox's loopback. openshell runs ssh
    # in the foreground; it ends when the sandbox goes away, and systemd starts it again.
    systemd.services."matrix-server-t3code-forward" = lib.mkIf cfg.primary {
      description = "T3 Code on the tailnet: ${forwardAddress}:${toString cfg.port} into its sandbox";
      wantedBy = [ "multi-user.target" ];
      after = [ "matrix-server-t3code.service" "tailscaled.service" ];
      requires = [ "matrix-server-t3code.service" ];
      path = [ cli pkgs.openssh ];
      environment = {
        HOME = "${os.dataPath}/cli";
        XDG_CONFIG_HOME = "${os.dataPath}/cli/.config";
      };
      # The tailnet address appears a little after tailscaled starts; keep trying.
      startLimitIntervalSec = 0;
      serviceConfig = {
        ExecStart = "${cli}/bin/openshell forward start ${forwardAddress}:${toString cfg.port} ${lib.escapeShellArg cfg.sandboxName} -g ${lib.escapeShellArg gateway}";
        Restart = "always";
        RestartSec = "10s";
        SyslogIdentifier = "matrix-t3code-forward";
      };
    };
  } (lib.mkIf portal {
    systemd.services = import ./portal.nix { inherit pkgs config projectShell gateway; };
  }) ];
}
