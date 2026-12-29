# openshell — Claude Code and Codex with mediated sign-ins and a local network proxy.
#
# NVIDIA OpenShell: each sandbox reaches only what its policy allows. Nothing
# is left to do by hand after a switch: what can be made is made while NixOS
# builds, the rest runs by itself when it starts.
#
# How it works:
#   1. While NixOS builds: the release's three images are fetched, pinned by
#      digest (images.nix), and the sandbox image is built with Nix: Claude
#      Code, Codex (its settings in /etc/codex/config.toml: codex-config.nix)
#      and everyday command-line tools, with a policy that lets them read
#      /nix/store (OpenShell's own default reads only /bin, /usr, /lib and
#      /etc). A sandbox reaches no network of its own.
#   2. Runs OpenShell's gateway, its control plane, in a container, with the
#      images loaded into Docker before it starts. Each sandbox it makes is
#      two Docker containers: the agent's, which has no network at all, and
#      a supervisor that passes on provider traffic and connections to the
#      host's unrestricted HTTP and SOCKS proxy.
#   3. On its first start the gateway makes its own certificate authority
#      (dataPath/tls) and lets in only holders of its client certificate.
#      Its certificate also names this machine's tailnet address and names
#      (address, dnsName), so `openshell` on the other machines connects over
#      the tailnet.
#   4. matrix-server-openshell-setup, after every start: gives the gateway
#      CLIProxyAPI's client key as two providers, "claude" and "codex".
#      Claude Code and Codex in a sandbox talk to this machine's CLIProxyAPI
#      (modules/server/cliproxyapi: the Claude subscription, and the ChatGPT
#      login made in its web panel) as host.openshell.internal; they see a
#      stand-in key, and the supervisor puts the real one in only on their
#      own requests there. Nothing in a sandbox ever holds a subscription's
#      token. It also gives root and the main user the client certificate.
#      After a change of the image, a profile or the key it checks the whole
#      chain once: a throwaway sandbox asks Claude Code a sum, another asks
#      Codex, and a wrong answer fails the unit (the switch says so).
#   5. Imports modules/system/apps/openshell: the `openshell` command,
#      registered with this gateway under this machine's name. Other machines
#      import that module alone, and it fetches the client certificate from
#      here by itself.
#   6. Starts the independent sandboxes listed in services.openshell.shells
#      (shells.nix). Each has its own image and access settings.
#
# Use it:      import it in a host: imports = [ …/modules/server/openshell ];
# Settings:    import ../cliproxyapi on the subscription host, or supply proxyKey and
#              proxyPort for a loopback relay. services.cliproxyapi.apiKey comes from the vault (CLIProxyAPI's
#              client key; CLIProxyAPI itself holds the subscriptions' logins,
#              made in its web panel); user, address and dnsName, this
#              machine's, in the host file. For local shells without a model
#              provider, set proxyKey = null and address = "127.0.0.1".
#
# Claude Code or Codex in a new sandbox, kept until `openshell sandbox delete <name>`:
#   openshell sandbox create --provider claude -- claude
#   openshell sandbox create --provider codex -- codex
#   openshell sandbox create --provider claude --provider codex   (both, in a shell)
# Codex starts with codexModel (`codex -m <model>` or /model for another that CLIProxyAPI lists).
# Programs that ignore proxy settings still need a direct network rule.
{ config, pkgs, pkgs-unstable, lib, ... }:
let
  cfg = config.services.openshell;
  shellVolumes = lib.any (shell: shell.paths != [ ] || shell.skills != [ ]) cfg.shells;

  home = config.users.users.${cfg.user}.home;   # the main user's

  # CLIProxyAPI's client key, which the provider hands to Claude Code's requests, and where a
  # sandbox reaches CLIProxyAPI: the host, as OpenShell names it (its supervisor runs on the host's
  # network, so this is the host's own loopback; no other address is opened for it).
  apiKey = cfg.proxyKey;
  cliproxyapiUrl = "http://host.openshell.internal:${toString cfg.proxyPort}";

  # The supervisor resolves host.openshell.internal to this host's loopback.
  # Keep this listener separate from the subscription relay. A mixed inbound
  # accepts HTTP CONNECT and SOCKS5, including remote name resolution.
  networkPort = 3129;
  networkConfig = pkgs.writeText "openshell-network.json" (builtins.toJSON {
    log.level = "warn";
    inbounds = [ { type = "mixed"; listen = "127.0.0.1"; listen_port = networkPort; } ];
    outbounds = [ { type = "direct"; } ];
  });
  proxyAddress = "host.openshell.internal:${toString networkPort}";
  noProxy = "localhost,127.0.0.1,::1,host.openshell.internal,policy.local";
  javaProxy = host: lib.concatStringsSep " " [
    "-Dhttp.proxyHost=${host}" "-Dhttp.proxyPort=${toString networkPort}"
    "-Dhttps.proxyHost=${host}" "-Dhttps.proxyPort=${toString networkPort}"
    "-Dhttp.nonProxyHosts=localhost|127.*|[::1]|host.openshell.internal|policy.local"
  ];
  defaultJavaProxy = javaProxy "host.openshell.internal";
  localJavaProxy = javaProxy "127.0.0.1";
  networkEnv = [
    "http_proxy=http://${proxyAddress}" "HTTP_PROXY=http://${proxyAddress}"
    "https_proxy=http://${proxyAddress}" "HTTPS_PROXY=http://${proxyAddress}"
    "all_proxy=socks5h://${proxyAddress}" "ALL_PROXY=socks5h://${proxyAddress}"
    "no_proxy=${noProxy}" "NO_PROXY=${noProxy}" "NODE_USE_ENV_PROXY=1"
    "JAVA_TOOL_OPTIONS=${defaultJavaProxy}"
  ];
  networkKeys = map (entry: builtins.head (lib.splitString "=" entry)) networkEnv;
  networkRule = {
    # Only this local port carries a raw stream. Inspecting it as an origin
    # server rejects proxy requests. Clients validate the destination's TLS.
    endpoints = [ { host = "host.openshell.internal"; port = networkPort; protocol = "tcp"; tls = "skip"; } ];
    binaries = [ { path = "/**"; } ];
  };
  networkPolicy = "network_policies: " + builtins.toJSON { matrix_network = networkRule; } + "\n";
  # OpenShell strips ambient proxy variables. Restore only the settings
  # supplied by pm, leaving disabled or individually removed entries unset.
  # The launcher sends the host default for older images without a relay.
  projectExports = lib.concatMapStringsSep "\n" (key: ''
    if [[ ! -v ${key} && -v PROJECT_PROXY_${key} ]]; then
      export ${key}="$PROJECT_PROXY_${key}"
    fi
  '') networkKeys + ''
    if [[ ''${JAVA_TOOL_OPTIONS-} == ${lib.escapeShellArg defaultJavaProxy} ]]; then
      export JAVA_TOOL_OPTIONS=${lib.escapeShellArg localJavaProxy}
    fi
  '';
  networkExports = project: if project then projectExports else "export " + lib.escapeShellArgs networkEnv;
  # Gradle can retain sockets after the remote end closes. OpenShell
  # counts each one against its 96 streams until both ends close. Give
  # Java its own listener inside the project sandbox. Bound its share of
  # the streams and release the upstream side one second after EOF.
  startJavaProxy = ''
    if [[ ''${PROJECT_PROXY_JAVA_TOOL_OPTIONS-} == ${lib.escapeShellArg defaultJavaProxy} ]]; then
      ${pkgs.socat}/bin/socat -d0 -t1 \
        TCP4-LISTEN:${toString networkPort},bind=127.0.0.1,reuseaddr,backlog=64,fork,max-children=64 \
        TCP4:${proxyAddress} </dev/null &
    fi
  '';
  # OpenShell strips ambient proxy variables when starting a workload.
  # A command like `sh -c` never reads /etc/profile. Restore the defaults
  # at entry, preserving explicit proxy settings and the sh/bash argv[0].
  networkSetup = project: let
    exports = if project then projectExports else ''
      if [[ ! -v HTTPS_PROXY && ! -v https_proxy ]]; then
        ${networkExports false}
      fi
    '';
  in ''
    for tool in sh bash claude codex curl git; do
      if ! test -L "bin/$tool"; then continue; fi
      target="$(readlink "bin/$tool")"
      printf '%s\n' '#!${pkgs.bashInteractive}/bin/bash' \
        ${lib.escapeShellArg exports} \
        "exec -a \"\$0\" \"$target\" \"\$@\"" >"etc/openshell/$tool"
      chmod 755 "etc/openshell/$tool"
      ln -sfn "/etc/openshell/$tool" "bin/$tool"
    done
  '';

  # The `openshell` command (the client module installs it) and the
  # release's images: the same release, or the build stops.
  cli = pkgs.callPackage ../../system/apps/openshell/package.nix { };
  images = pkgs.callPackage ./images.nix { };

  serviceName = "matrix-server-openshell";
  docker = "${config.virtualisation.docker.package}/bin/docker";

  # Docker can leave a bridge endpoint behind after removing the container.
  # A forced disconnect by name also works for endpoints without a container.
  gatewayNetwork = pkgs.writeShellApplication {
    name = "openshell-gateway-network";
    runtimeInputs = [ config.virtualisation.docker.package pkgs.jq ];
    text = ''
      unset DOCKER_CONTEXT
      export DOCKER_HOST=unix:///run/docker.sock
      gateway_owner() {
        docker network inspect bridge | jq -r '
          .[0].Containers // {} | to_entries[] | select(.value.Name == "${serviceName}") | .key'
      }
      owner=$(gateway_owner)
      if [[ -z $owner ]]; then exit 0; fi

      # Inspect stopped containers too. A renamed container can still own
      # the endpoint by ID. Never treat a failed lookup as an empty list.
      containers=$(docker container ls --all --no-trunc --format '{{.ID}} {{.Names}}')
      while read -r id name; do
        if [[ $id == "$owner" || $name == ${serviceName} ]]; then
          echo "A container still owns the OpenShell gateway name or endpoint." >&2
          exit 1
        fi
      done <<< "$containers"

      echo "Removing the leftover ${serviceName} endpoint from Docker's bridge."
      if ! docker network disconnect --force bridge ${serviceName}; then
        # Docker may have finished cleanup between inspection and disconnect.
        owner=$(gateway_owner)
        [[ -z $owner ]]
      fi
    '';
  };

  # The name the gateway has in every `openshell`: this machine's.
  gatewayName = config.networking.hostName;
  tlsDir = "${cfg.dataPath}/tls";

  # Every name the gateway's certificate is good for, besides OpenShell's
  # own (localhost, 127.0.0.1, …): how the tailnet reaches this machine, and
  # the name sandboxes may call it by.
  serverNames = lib.unique (lib.filter (name: name != null && name != "") [
    "host.openshell.internal"
    cfg.address
    cfg.dnsName
    config.networking.hostName
  ]);

  # What a sandbox may touch, shipped in the image (OpenShell reads
  # /etc/openshell/policy.yaml when a sandbox is made without a policy).
  # OpenShell's default with /nix/store added, where every program in this
  # image lives. Providers supply their own separate sign-in rules.
  sandboxPolicy = pkgs.writeText "openshell-policy.yaml" (''
    version: 1
    filesystem_policy:
      include_workdir: true
      read_only:
        - /bin
        - /usr
        - /lib
        - /etc
        - /proc
        - /dev/urandom
        - /var/log
        - /nix/store
      read_write:
        - /tmp
        - /dev/null
    landlock:
      compatibility: best_effort
  '' + networkPolicy);

  # Codex's settings in the image: CLIProxyAPI on the host, the provider's key (codex-config.nix).
  codexConfig = import ./codex-config.nix {
    inherit pkgs;
    port = cfg.proxyPort;
    model = cfg.codexModel;
  };

  # The image every sandbox starts from. The agent runs as "sandbox"
  # (1000), and its home is the sandbox's workspace, /sandbox.
  sandboxImage = pkgs.dockerTools.streamLayeredImage {
    name = "localhost/matrix-openshell-sandbox";
    contents = [
      pkgs.dockerTools.binSh
      pkgs.dockerTools.usrBinEnv
      pkgs.dockerTools.caCertificates
      (pkgs.dockerTools.fakeNss.override {
        extraPasswdLines = [ "sandbox:x:1000:1000:sandbox:/sandbox:/bin/bash" ];
        extraGroupLines = [ "sandbox:x:1000:" ];
      })
    ] ++ lib.optionals (apiKey != null) [ cfg.claudePackage cfg.codexPackage ] ++ cfg.sandboxPackages;
    extraCommands = ''
      mkdir -p etc/openshell etc/codex tmp sandbox
      cp ${sandboxPolicy} etc/openshell/policy.yaml
      ${lib.optionalString (apiKey != null) "cp ${codexConfig} etc/codex/config.toml"}
      ${networkSetup false}
      # OpenShell reads the users through Docker's file copy, which hands
      # over a link as a link: real files instead of links into /nix/store.
      for file in passwd group; do
        cp --remove-destination "$(readlink -f etc/$file)" etc/$file
      done
      chmod 1777 tmp
    '';
    fakeRootCommands = ''
      chown 1000:1000 sandbox
    '';
    config = {
      User = "1000:1000";
      WorkingDir = "/sandbox";
      # OpenShell creates a short-lived container from the image (to read
      # its users) without naming a command, and Docker refuses an image
      # that has none.
      Cmd = [ "/bin/bash" ];
      Env = [
        "HOME=/sandbox"
        "USER=sandbox"
        "PATH=/bin:/usr/bin"
        "LANG=C.UTF-8"
        "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
        # Claude Code sends nothing but its own requests: no telemetry, error
        # reports or update checks.
        "DISABLE_TELEMETRY=1"
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1"
        # Nor the MCP servers of the claude.ai account, which it would try
        # to reach through Anthropic's MCP proxy.
        "ENABLE_CLAUDEAI_MCP_SERVERS=false"
        # Claude through this machine's CLIProxyAPI; the provider fills in
        # ANTHROPIC_AUTH_TOKEN (a stand-in in here).
        "ANTHROPIC_BASE_URL=${cliproxyapiUrl}"
      ] ++ networkEnv;
    };
  };
  sandboxImageRef = "${sandboxImage.imageName}:${sandboxImage.imageTag}";

  # CLIProxyAPI, as OpenShell's provider type: its client key goes into
  # ANTHROPIC_AUTH_TOKEN (a stand-in, in the sandbox), and the real one goes
  # out only as the Authorization header of Claude Code's requests to
  # CLIProxyAPI on the host. Plain HTTP on the host's loopback, which the
  # supervisor reads and fills in without any TLS.
  #
  # OpenShell knows a program by the file it really runs: bin/.claude-wrapped,
  # which the bin/claude wrapper starts. Any version's, so a sandbox made
  # from an older image keeps working after Claude Code is updated; in a
  # sandbox /nix/store is read-only, so nothing there can pose as it.
  claudeStorePaths = "/nix/store/*-${cfg.claudePackage.pname or "claude-code"}-*";
  claudeProfile = {
    id = "claude-cliproxyapi";
    display_name = "Claude Code (CLIProxyAPI)";
    description = "Claude Code on the Claude subscription, through this machine's CLIProxyAPI";
    category = "agent";
    inference_capable = true;
    credentials = [
      {
        name = "api_key";
        description = "CLIProxyAPI's client key";
        env_vars = [ "ANTHROPIC_AUTH_TOKEN" ];
        required = true;
        auth_style = "bearer";
        header_name = "authorization";
      }
    ];
    discovery.credentials = [ "api_key" ];
    endpoints = [
      {
        host = "host.openshell.internal";
        port = cfg.proxyPort;
        protocol = "rest";
        access = "full";
        enforcement = "enforce";
      }
    ];
    binaries = [
      "${claudeStorePaths}/bin/.claude-wrapped"
      "${claudeStorePaths}/bin/claude"
    ];
  };

  # Codex the same way: CLIProxyAPI's client key in CLIPROXYAPI_API_KEY (a stand-in in the
  # sandbox; codex-config.nix names it), sent as the Authorization header to CLIProxyAPI only,
  # from the Nix store's bin/codex only, any version's.
  codexStorePaths = "/nix/store/*-${cfg.codexPackage.pname or "codex"}-*";
  codexProfile = {
    id = "codex-cliproxyapi";
    display_name = "Codex (CLIProxyAPI)";
    description = "Codex on the ChatGPT login, through this machine's CLIProxyAPI";
    category = "agent";
    inference_capable = true;
    credentials = [
      {
        name = "api_key";
        description = "CLIProxyAPI's client key";
        env_vars = [ "CLIPROXYAPI_API_KEY" ];
        required = true;
        auth_style = "bearer";
        header_name = "authorization";
      }
    ];
    discovery.credentials = [ "api_key" ];
    inherit (claudeProfile) endpoints;
    binaries = [ "${codexStorePaths}/bin/codex" ];
  };

  # Project credentials are shared by both agents through the installed tool.
  projectProvider = name: spec: let
    # Let the service enforce the account's permissions. The binary and
    # HTTPS host still determine where OpenShell can supply this token.
    endpoint = {
      host = spec.host;
      port = 443;
      protocol = "rest";
      access = "full";
      enforcement = "enforce";
    };
  in {
    inherit name;
    inherit (spec) keyVariable item;
    profile = {
      id = "${name}-api";
      display_name = spec.binary;
      description = "Matrix project access for ${spec.binary}";
      category = "source_control";
      credentials = [{
        name = "api_token";
        description = "Vault token for ${spec.binary}";
        env_vars = [ spec.keyVariable ];
        required = true;
        auth_style = if spec.header == "authorization" then "bearer" else "header";
        header_name = spec.header;
      }];
      discovery.credentials = [ "api_token" ];
      # gh uses REST for issue comments and GraphQL mutations for Projects.
      endpoints = [ endpoint ] ++ lib.optional (spec.host == "api.github.com") (endpoint // {
        path = "/graphql";
        protocol = "graphql";
      });
      binaries = [ "/nix/store/*-${spec.binary}-*/bin/${spec.binary}"
                   "/nix/store/*-${spec.binary}-*/bin/.${spec.binary}-wrapped" ];
    };
  };
  providers = lib.optionals (apiKey != null) [
    { name = "claude"; profile = claudeProfile; keyVariable = "ANTHROPIC_AUTH_TOKEN"; }
    { name = "codex"; profile = codexProfile; keyVariable = "CLIPROXYAPI_API_KEY"; }
  ] ++ lib.mapAttrsToList projectProvider cfg.projectCredentials;
  # OpenShell reads a profile file by its extension.
  profileFile = provider: pkgs.writeText "${provider.profile.id}.json" (builtins.toJSON provider.profile);

  # The gateway's settings. The listener is set on its command line instead
  # (the image's own arguments would win over this file anyway).
  gatewayConfig = (pkgs.formats.toml { }).generate "openshell-gateway.toml" {
    openshell = {
      version = 2;
      gateway = {
        log_level = "info";
        compute_driver = "docker";
      };
      drivers.docker = {
        socket_path = "/var/run/docker.sock";
        default_image = sandboxImageRef;
        # Named here, so they are exactly the ones loaded below.
        supervisor_image = images.supervisor.ref;
        sandbox_runtime_image = images.sandbox.ref;
        # Every image is loaded here, never pulled.
        image_pull_policy = "if_not_present";
        sandbox_label = "openshell";
        # NixOS runs Docker without AppArmor.
        app_armor_profile = "Unconfined";
        # Mounts a sandbox may ask for: only Docker volumes labelled
        # openshell.ai/sandbox-attachable (OpenShell's own admission rule).
        allow_driver_config = cfg.allowDriverConfig || shellVolumes;
        # Bind-backed *named volumes* need this too. Keep admission on so
        # arbitrary host paths (which cannot carry labels) stay forbidden.
        enable_bind_mounts = cfg.projectVolumes || shellVolumes;
        resource_admission.enabled = true;
      };
    };
  };

  setupScript = pkgs.writeShellApplication {
    name = "matrix-openshell-setup";
    # openssh: openshell attaches to a sandbox by running `ssh`.
    runtimeInputs = [ cli pkgs.openssh pkgs.jq pkgs.coreutils pkgs.diffutils pkgs.gnugrep pkgs.util-linux ];
    text = ''
      gateway=${lib.escapeShellArg gatewayName}
      endpoint=${lib.escapeShellArg "https://127.0.0.1:${toString cfg.port}"}
      tls_dir=${lib.escapeShellArg tlsDir}
      state_dir=${lib.escapeShellArg "${cfg.dataPath}/cli"}
      image_ref=${lib.escapeShellArg sandboxImageRef}
      providers=(
      ${lib.concatMapStringsSep "\n" (provider: "  " + lib.escapeShellArg
        "${provider.name} ${provider.profile.id} ${profileFile provider} ${provider.keyVariable} ${provider.item or ""}") providers}
      )
      user_name=${lib.escapeShellArg cfg.user}
      user_group=users
      user_home=${lib.escapeShellArg home}
      self_check=${if cfg.selfCheck then "1" else "0"}
    '' + import ./setup-script.nix { };
  };
in
{
  imports = [
    ../../system/apps/openshell      # the `openshell` command, registered with this gateway
    ./shells.nix
  ];

  options.services.openshell = {
    projectCredentials = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submodule {
        options = lib.genAttrs [ "item" "binary" "keyVariable" "host" "header" ] (_: lib.mkOption {
          type = lib.types.nonEmptyStr;
        });
      });
      default = { };
      description = ''
        Project tool providers. Each maps a vault item's key to one executable
        and HTTPS host, allowing all operations the key permits there.
      '';
    };
    proxyKey = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = config.services.cliproxyapi.apiKey or "";
      defaultText = lib.literalExpression "config.services.cliproxyapi.apiKey";
      description = "Client key for the host's CLIProxyAPI endpoint. Set null to omit both model providers.";
    };
    proxyPort = lib.mkOption {
      type = lib.types.port;
      default = config.services.cliproxyapi.settings.server.port or 8017;
      defaultText = lib.literalExpression "config.services.cliproxyapi.settings.server.port";
      description = "Loopback port for CLIProxyAPI or a relay to it.";
    };
    projectVolumes = lib.mkEnableOption "labelled Docker volumes backed by project folders";

    user = lib.mkOption {
      type = lib.types.str;
      description = "The main user, who gets the gateway's client certificate. Set it in the host file.";
    };

    address = lib.mkOption {
      type = lib.types.str;
      example = "100.64.0.1";
      description = "This machine's Tailscale address, which the gateway's certificate names. Set it in the host file (from the vault).";
    };

    dnsName = lib.mkOption {
      type = lib.types.str;
      example = "mjolnir.tail1234.ts.net";
      description = "This machine's MagicDNS name, which the gateway's certificate names. Set it in the host file.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8016;
      description = ''
        Port the gateway answers on; `openshell` connects here.

        Sandboxes reach the gateway on it too, over this machine's own
        loopback, so it is the same port inside and outside the container.
        Nothing gets past it without the gateway's client certificate.
        Other machines take it from programs.openshell.port.
      '';
    };

    dataPath = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/openshell";
      description = ''
        Folder where the gateway keeps its state, readable by root only.

        gateway.db holds the sandboxes, the providers and the stored key;
        tls/ the gateway's certificate authority and certificates, which the
        copies on other machines must match (they copy new ones by
        themselves). Deleting it starts over: no sandboxes, new
        certificates. A sandbox's own files (/sandbox) live in its
        container, not here: they last until the sandbox is deleted.

        Keep it out of the user's folders (Storage/Data/AppData): it belongs
        to root, and tmpfiles refuses a root folder inside a user's.
      '';
    };

    claudePackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs-unstable.claude-code;
      defaultText = lib.literalExpression "pkgs-unstable.claude-code";
      description = ''
        Claude Code in the sandbox image.

        The only program the provider "claude" hands CLIProxyAPI's key to.
      '';
    };

    codexPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../../home-manager/apps/codex/package.nix { };
      defaultText = lib.literalExpression "OpenAI's Codex build (modules/home-manager/apps/codex/package.nix)";
      description = ''
        Codex in the sandbox image.

        The only program the provider "codex" hands CLIProxyAPI's key to.
        The same build as the home app's, newer than nixpkgs' (it knows
        CLIProxyAPI's newest GPT model).
      '';
    };

    codexModel = lib.mkOption {
      type = lib.types.str;
      default = cfg.codexPackage.newestModel or "gpt-6.3-astra";
      defaultText = lib.literalExpression "the newest model codexPackage knows";
      example = "gpt-6.2-sol";
      description = ''
        The model Codex starts with in a sandbox: one CLIProxyAPI lists.

        `codex -m <model>` or /model, which lists them all with their effort
        levels, picks another for a session.
      '';
    };

    sandboxPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = with pkgs; [
        bashInteractive coreutils findutils gnugrep gnused gawk diffutils gnupatch
        gnutar gzip xz unzip less which procps git curl ripgrep jq nano
      ];
      description = ''
        Programs in the sandbox image besides Claude Code and Codex.

        Add what the agent should be able to run (python3, nodejs, …).
        Proxy-aware programs can reach any destination through the host.
      '';
    };

    allowDriverConfig = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Let a sandbox mount a Docker volume (sandbox create --driver-config-json).

        Only volumes labelled openshell.ai/sandbox-attachable=true and
        openshell.ai/sandbox-attachable-workspace=default are admitted. On
        for modules/server/t3code, whose threads and projects must outlive
        its sandbox.
      '';
    };

    selfCheck = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Ask Claude Code and Codex a sum, each from a throwaway sandbox, after each change.

        Runs once after the sandbox image, a profile or the key changes,
        and fails matrix-server-openshell-setup (which the switch reports)
        when an answer does not come back. Each check is one short request
        on a subscription.
      '';
    };
  };

  config = {
    # Keep the configured image available even before the first sandbox starts.
    lib.matrixImages.sandbox = sandboxImageRef;
    lib.openshellNetwork = {
      inherit networkRule networkEnv networkKeys networkPolicy networkExports networkSetup startJavaProxy projectProvider;
    };

    # Both project owners have lingering user managers, including before
    # login. No firewall port or listener on a physical interface is needed.
    systemd.user.services.matrix-openshell-network = {
      description = "HTTP and SOCKS proxy for OpenShell";
      wantedBy = [ "default.target" ];
      unitConfig.ConditionUser = cfg.user;
      serviceConfig = {
        ExecStart = "${lib.getExe pkgs.sing-box} run -c ${networkConfig}";
        Restart = "on-failure";
        RestartSec = "5s";
        NoNewPrivileges = true;
      };
    };
    assertions = [
      {
        assertion = apiKey != null || lib.all (shell:
          lib.intersectLists [ "codex" "claude" ] shell.providers == [ ]) cfg.shells;
        message = "OpenShell needs a proxyKey for shells that use Codex or Claude.";
      }
      {
        assertion = apiKey != "";
        message = ''
          services.openshell gives its sandboxes Claude through CLIProxyAPI,
          which refuses a request without its client key. Set it in the
          host file from the vault:

            services.cliproxyapi.apiKey = vault."key-server-cliproxyapi".key;
        '';
      }
      {
        assertion = cli.version == images.version;
        message = ''
          OpenShell's command is ${cli.version}
          (modules/system/apps/openshell/package.nix) but its images are
          ${images.version} (modules/server/openshell/images.nix). They must
          be the same release: update both together.
        '';
      }
    ];

    # This machine's own `openshell` uses this gateway, over its loopback.
    programs.openshell = {
      server = lib.mkDefault gatewayName;
      serverDnsName = lib.mkDefault cfg.dnsName;
      user = cfg.user;
      port = cfg.port;
    };

    # A client can still use a different default gateway for its existing
    # sandboxes and T3 pairing. Project sessions always select this one by name.
    environment.etc."openshell/gateways/${gatewayName}/metadata.json" =
      lib.mkIf (config.programs.openshell.server != gatewayName) {
        text = builtins.toJSON {
          name = gatewayName;
          gateway_endpoint = "https://127.0.0.1:${toString cfg.port}";
          is_remote = false;
          gateway_port = 0;
          auth_mode = "mtls";
        };
      };

    virtualisation.docker.enable = true;   # the gateway and every sandbox are Docker containers

    # The gateway runs as root and writes its database and keys here.
    systemd.tmpfiles.rules = [
      "d ${cfg.dataPath} 0700 root root -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers.${serviceName} = {
        image = images.gateway.ref;
        imageFile = images.gateway.file;   # loaded from the Nix store, never pulled
        # root: it creates the sandboxes through Docker's socket and writes
        # dataPath (OpenShell's own compose setup runs it the same way).
        user = "0";
        cmd = [ "--bind-address" "0.0.0.0" "--port" (toString cfg.port) ];
        # The supervisors (host network) come back to 127.0.0.1:<port>; other
        # machines come over the tailnet (on a tailnet-only machine Docker's
        # published ports answer nowhere else).
        ports = [ "${lib.optionalString (cfg.address == "127.0.0.1" || config.programs.openshell.server != gatewayName) "127.0.0.1:"}${toString cfg.port}:${toString cfg.port}" ];
        volumes = [
          "/run/docker.sock:/var/run/docker.sock"
          # At the same path inside: Docker, outside, mounts the files the
          # gateway prepares here into the sandboxes by this path.
          "${cfg.dataPath}:${cfg.dataPath}"
          "${gatewayConfig}:/etc/openshell/gateway.toml:ro"
        ];
        environment = {
          OPENSHELL_GATEWAY_CONFIG = "/etc/openshell/gateway.toml";
          OPENSHELL_DB_URL = "sqlite:${cfg.dataPath}/gateway.db?mode=rwc";
          # Its certificates: TLS on, and only the client certificate let in.
          OPENSHELL_LOCAL_TLS_DIR = tlsDir;
          HOME = cfg.dataPath;
          XDG_DATA_HOME = cfg.dataPath;
          OPENSHELL_TELEMETRY_ENABLED = "false";
        };
      };
    };

    # Run the check after the OCI module removes the old container. Bound
    # retries so a broken gateway cannot keep restarting setup mid-switch.
    systemd.services."docker-${serviceName}" = {
      startLimitIntervalSec = 300;
      startLimitBurst = 3;
      serviceConfig = {
        ExecStartPre = lib.mkAfter [ (lib.getExe gatewayNetwork) ];
        TimeoutStartSec = lib.mkForce "15min";
        RestartSec = "5s";
      };

      # Before the gateway starts: every image it uses, from the Nix store (it
      # asks for the supervisor and runtime images as it starts), and its
      # certificates. They are made on the first start, and again (with a new
      # authority) only when the names change; the setup service and the
      # other machines' copies then follow by themselves.
      preStart = lib.mkAfter ''
        ${docker} image inspect ${images.gateway.ref} >/dev/null 2>&1 \
          || ${docker} load -i ${images.gateway.file}
        ${docker} image inspect ${images.supervisor.ref} >/dev/null 2>&1 \
          || ${docker} load -i ${images.supervisor.file}
        ${docker} image inspect ${images.sandbox.ref} >/dev/null 2>&1 \
          || ${docker} load -i ${images.sandbox.file}
        ${docker} image inspect ${sandboxImageRef} >/dev/null 2>&1 \
          || ${sandboxImage} | ${docker} load

        ${docker} run --rm --user 0 \
          -e HOME=${cfg.dataPath} \
          -v ${cfg.dataPath}:${cfg.dataPath} \
          ${images.gateway.ref} generate-certs --output-dir ${tlsDir} \
          ${lib.concatMapStringsSep " " (name: "--server-san ${lib.escapeShellArg name}") serverNames}
      '';
    };

    # Refresh just the project tools after the vault owner pulls rotated keys.
    systemd.paths.matrix-openshell-project-credentials = lib.mkIf (cfg.projectCredentials != { }) {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = "/run/matrix-vault/vault.json";
    };
    systemd.services.matrix-openshell-project-credentials = lib.mkIf (cfg.projectCredentials != { }) {
      description = "Refresh OpenShell project providers from the Matrix vault";
      after = [ "${serviceName}-setup.service" ];
      requires = [ "${serviceName}-setup.service" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe setupScript} project-credentials";
      };
    };

    # After every start of the gateway (Requires: a restart of it reruns this).
    systemd.services."${serviceName}-setup" = {
      description = "Ready OpenShell: Claude Code and Codex through CLIProxyAPI, the client certificates, a check";
      wantedBy = [ "multi-user.target" ];
      after = [ "docker-${serviceName}.service" "cliproxyapi.service" ];
      requires = [ "docker-${serviceName}.service" ];
      # The keys the providers get (providers above): CLIProxyAPI's client key, for each.
      environment = {
        NO_COLOR = "1";
        OPENSHELL_TELEMETRY_ENABLED = "false";
      } // lib.optionalAttrs (apiKey != null) {
        ANTHROPIC_AUTH_TOKEN = apiKey;
        CLIPROXYAPI_API_KEY = apiKey;
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        SyslogIdentifier = "matrix-openshell-setup";
        ExecStart = lib.getExe setupScript;
        # The check makes two sandboxes and waits for Claude Code and Codex; never hang a switch.
        TimeoutStartSec = "25min";
      };
    };
  };
}
