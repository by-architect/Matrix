# TEMPLATE — the starting point for a new server app (a Docker container).
#
# How to use it:
#   1. Copy to modules/server/<app>/default.nix.
#   2. Fill in the four values in `let` and the container settings.
#   3. Import it in the hosts that run it:
#        imports = [ ../../modules/server/<app> ];
#      An imported app is on. A host sets only what it changes:
#        services.<app>.port = 8020;
#
# Import ../../modules/server/music-gateway after mounting the music SSD.
# The library owner runs Storage Manager. Pick the Navidrome logins allowed
# to request missing tracks from a player with OpenSubsonic server search.
#   services.music-gateway = {
#     user = "riley";
#     library = "/mnt/local-storage-ssd/Musics";
#     requestUsers = [ "riley" ];
#   };
# On the Matrix vault server, listing only the library owner also permits
# requests from the shared administrator configured from login-server-admin.
# Use an empty list for library-only playback.
# Use Tailscale Serve on HTTPS port 4534 for players. The admin UI stays on loopback.
#
# Example for a host with T3 Code project shells:
#   services.t3code.projectHosts = [ "workstation" ];
# Include the local host name. The project image loads after activation
# and on first use. Check it with journalctl -b -u matrix-project-shell-image.
# Run `pm --pick` on the host to open a project in tmux. Add other project
# hosts to the list to include their checkouts over SSH. New branch windows
# run `pm shell codex resume --last` beside a host shell.
#   services.t3code.skillPool = ../../matrix/skills;
# This folder offers one public SKILL.md per skill. Run `pm shell skill` once
# in the project to choose which ones Codex and Claude can edit. Stop and
# reopen a running project after changing the selection.
# Give a selected skill extra tools and access through the host configuration.
#   services.t3code.skillSettings.android = import ../../matrix/skills/android/shell.nix;
# Attach the skill on every branch of one project alongside manual selections.
#   services.t3code.projectSkills.Example = [ "android" ];
#   services.t3code.skillSettings.review = {
#     packages = [ "nixfmt" ];
#     environment.REVIEW_TOOLS = "/sandbox/review";
#     paths = [ { source = "~/review"; target = "/sandbox/review"; mode = "rx"; } ];
#   };
# Project overrides take priority. Selecting android also turns on builds
# and ADB by default and shares all of ~/Opt read-only with executable access.
# Codex and Claude default to max effort in project shells. Local builds
# and checks such as `pmc limited nix flake check` work with builds off.
# For device or system builds, set services.project-manager.pmc.enable
# for the host user and run `pm shell config builds on` in the project
# on the host. Stop and reopen the shell to use the shared build group.
# With signing and a test publisher configured, `pmc apk build-publish test`
# sends only the new build to testers without asking questions.
#
# A Matrix host with the assistant room, voice service and OpenShell can
# run them through one private worker. Keep the model key on the host.
#   imports = [ ../../matrix/system/assistant-shell ];
#   services.agent.phoneAddress = net.hosts.logos.ip;
#   services.agent.model = "gpt-6.3-astra(high)";
#   services.agentTools.vision.model = config.services.agent.model;
#   services.agent.promptSkill = ../../matrix/shell-skills/personal-assistant;
# For a shell that needs just one direct connection, set its tcp entry
# alongside its other settings and leave network off.
#   tcp.web = { binary = lib.getExe pkgs.curl; host = "host.openshell.internal"; port = 3130; };
#
# Both `matrix shell notes codex` and `pm shell codex` paste images with
# Ctrl+V in tmux. Use Alt+V after starting Codex inside the shell.
# For a Clipboard Runner path like ~/.cache/dms-clipboard-runner/clipboard-42.png,
# paste the full path alone with Ctrl+Shift+V and press Y to send that image.
# Both use the desktop Codex shortcuts. Press Ctrl+G to open the draft
# in Neovim, then Vj"+y to copy two lines to the desktop clipboard.
# For remote tmux, map the desktop's SSH name to its incoming address.
# The server needs SSH access back to the desktop user running Wayland.
#   services.openshell.sshClipboardClients.laptop = "192.0.2.10";
#
# Each named shell keeps its managed agent homes across rebuilds.
#   services.openshell.shells = [ { name = "notes"; packages = [ pkgs.codex ]; } ];
#   matrix shells notes codex resume
# For an independent shell, set skills directly on its entry in
# services.openshell.shells. An entry with pkgs.codex can set
#   skills = [ ../../matrix/shell-skills/manage-inbox ];
# To share edits with a project that selected matrix from the pool above,
# attach the same folder on this machine. Both shells and their agents edit
# /sandbox/skills/matrix/SKILL.md and keep changes across rebuilds.
#   skills = [ ../../matrix/skills/matrix ];
# Set readOnlySkills = true for all skills or list just the protected ones.
# The config shell shares Matrix skill edits and protects the diagnostic skill.
#   skills = [ ../../matrix/skills/matrix ../../matrix/shell-skills/system-helper ];
#   readOnlySkills = [ "system-helper" ];
# Set optional = true on a path to start without it when the source is missing.
#   paths = [ { source = "~/Drafts"; target = "/sandbox/drafts"; optional = true; } ];
# The config shell keeps your folder and shares the whole Matrix project
# at /sandbox/Projects/Matrix, including its secrets/ folder.
#   matrix shell config
#   matrix shell config --path Matrix/assets ls
#   matrix shell config --path Matrix/branches/main codex
# Inside, edit the project branch and compare it with the read-only ~/Matrix.
#   ls /sandbox/Matrix/matrix/helpers
# Read a host file as the login user. The command prints a private copy's path.
#   system-helper read /etc/os-release
# The config shell uses the public web proxy for curl, Git over HTTPS and glab.
#   git ls-remote https://github.com/NixOS/nixpkgs.git HEAD
# Set autoCredentials = false on a shell to skip automatic project sign-ins.
# Check remote diagnostics separately.
#   system-helper --host mjolnir journalctl -b -p err
#   matrix update mjolnir --log
# Only the host helper service joins the group for read-only storage checks.
# Use the same commands on peers allowed by matrix.machine.access.
#   system-helper du /var/lib
#   system-helper --host mjolnir docker system df -v
#   system-helper --host mjolnir du server-data
# On a machine without a model relay, set services.openshell.proxyKey = null
# and services.openshell.address = "127.0.0.1" for a local gateway.
# Import ../../modules/server/planner to run the separate planner shell.
#   services.planner.projectsFolder = "Projects";
#   services.planner.linkRooms = config.services.synapse.karakeepLinks.rooms;
#
# With Synapse message logging and Karakeep configured, link attachments
# in a selected room to the archive in Nextcloud Files. Captions become notes.
#   imports = [ ../../modules/server/synapse/karakeep-links.nix ];
#   services.synapse.logMediaPath = "/home/riley/Storage/Pictures/Chat";
#   services.synapse.karakeepLinks.rooms = [ "!photos:example.invalid" ];
#   services.synapse.karakeepLinks.nextcloudUrl = "https://cloud.example.invalid";
#
# List mail, GitHub, GitLab and Buy Me a Coffee messages that need an answer
# in Nextcloud Tasks. Your reply checks the task, and an answer reopens it.
#   imports = [ ../../matrix/system/social ];
#   services.social.mailboxes = [ "work" ];
#   services.social.listName = "response";
# The Matrix import supplies the private accounts file from the vault.
# For Buy Me a Coffee donation and membership notes, save the access token
# with `matrix vault key add buymeacoffee`. A selected mailbox also picks up
# alerts such as "Ada sent you a message" without a token.
# A task like "reader@example.invalid · Meeting time" has the email text
# in its description and one link to the exact message in its Matrix room.
# For a standalone host, import ../../modules/server/social and set
# services.social.accountsFile (its fields are listed in social.py).
# Every source is checked each minute. A manual check also rereads Inbox
# and Sent headers since installation to recover missed mail.
#   systemctl start matrix-social-check
#
# Nothing imports this file, so it cannot switch on by accident. At the end:
# every option of every existing server app.
#
# Rules every server app follows:
#   - No `enable`: importing the app turns it on. It imports what it needs
#     itself (../common.nix for the shared data folder, another app it plugs
#     into), so one import is always enough.
#   - Options live at services.<app>, next to NixOS's own options of that
#     name: nixpkgs has nextcloud, n8n, ollama, … too. Never declare an
#     option NixOS already has there (the build stops with "already
#     declared"): use NixOS's own instead, as ollama uses services.ollama.port.
#   - Anything a host may change is an option with a default (ports above all).
#   - The container is named matrix-server-<app>; `matrix services` finds it.
#   - Images are pinned to a version: `:latest` turns a restart into an
#     unplanned upgrade, which breaks apps that migrate their database.
#   - A secret is an option of the app (someToken below), never a value in
#     this file: the host file sets it from the vault:
#       services.<app>.someToken = vault."<item>".key;
#
# From `docker run` to Nix (virtualisation.oci-containers):
#   --name x          containers."matrix-server-<app>"
#   image:tag args    image = "…";  cmd = [ … ];
#   -p 8080:80        ports = [ "8080:80" ];
#   -v /a:/b[:ro]     volumes = [ "/a:/b" ];   (prefer folders under dataPath)
#   -e K=V            environment = { K = "V"; };   --env-file: environmentFiles
#   --network n       networks = [ "n" ];   -u: user   -w: workdir
#   --device, --cap-*   devices = [ … ];  capabilities = { NET_RAW = false; };
#   anything else     extraOptions = [ "--init" "--shm-size=1g" ];
#   -d, --rm, --restart   not needed: systemd runs and restarts the container.
# Two traps: `$HOME`/`${DISPLAY}` in upstream docs are shell variables — write
# real values. And a named volume keeps files the image ships at that path;
# a bind mount hides them (use a named volume for the app's own program dir).
#
# Several containers (app + Postgres + Redis): make a docker network in a
# oneshot unit, join each container with `--network=<app>-net`, order them
# with dependsOn, and merge systemd settings with lib.mkMerge (never `//`).

{ config, pkgs, lib, ... }:
let
  appName = "";          # the app's name: <app>
  internalPort = "";     # the port inside the container, e.g. "80"
  externalPort = 0;      # the default port on this machine, e.g. 8020
  image = "";            # a pinned image, e.g. "vendor/app:1.2.3"
in
{
  imports = [ ../common.nix ];             # the shared AppData/server folder

  options.services.${appName} = {
    user = lib.mkOption {                  # whose its folders are: no default, the host names it
      type = lib.types.str;
      description = "The user ${appName}'s folders belong to, who may also use docker without sudo: the machine's main user.";
    };

    port = lib.mkOption {                  # port on this machine
      type = lib.types.port;
      default = externalPort;
      description = "Port ${appName}'s web page is published on.";
    };

    dataPath = lib.mkOption {              # where the app keeps its data
      type = lib.types.str;
      default = "/var/lib/${appName}";
      description = ''
        Folder where ${appName} keeps its data.

        Say what lives there (database, uploads, …), so a reader knows
        whether it is safe to delete.
      '';
    };

    image = lib.mkOption {                 # the container image, pinned
      type = lib.types.str;
      default = image;
      description = "Container image, pinned to a version.";
    };

    someToken = lib.mkOption {             # a secret: no default, the host file sets it from the vault
      type = lib.types.str;                # (one the app can do without: default = ""; and check for "")
      description = ''
        Say what it is in one sentence, like "Token ${appName} signs its logins with".

        Private: set it in the host file from the vault.
      '';
    };

    # (Where NixOS has a services.<app> with its own openFirewall, use that
    # one instead: set its default here with lib.mkDefault in `config`.)
    openFirewall = lib.mkOption {          # open the port for other machines
      type = lib.types.bool;
      default = true;
      description = "Open `port` in the firewall.";
    };
  };

  config = {
    virtualisation.docker.enable = true;                            # Docker, which runs the container
    users.users.${config.services.${appName}.user}.extraGroups = [ "docker" ];   # the user may run docker

    # The data folder belongs to the user, not root: tmpfiles refuses to work
    # below a folder whose owner differs from its parent ("unsafe path
    # transition"), which would break every app under Storage/Data/AppData.
    systemd.tmpfiles.rules = [
      "d ${config.services.${appName}.dataPath} 0777 ${config.services.${appName}.user} users -"
    ];

    virtualisation.oci-containers = {
      backend = "docker";
      containers."matrix-server-${appName}" = {
        image = config.services.${appName}.image;                                   # pinned image
        ports = [ "${toString config.services.${appName}.port}:${internalPort}" ];  # this machine : container
        volumes = [ "${config.services.${appName}.dataPath}:/data" ];              # data survives restarts
        environment = {
          SOME_TOKEN = config.services.${appName}.someToken;   # a secret: its option, set in the host file
        };
      };
    };

    networking.firewall.allowedTCPPorts =                  # only when openFirewall is on
      lib.optionals config.services.${appName}.openFirewall [ config.services.${appName}.port ];
  };
}

# ==== BEGIN GENERATED OPTION LIST (scripts/gen-template.sh) ====
#
# Every server app (modules/server) and its settings, with their defaults and what they do.
# A module is on once a host imports it (the path in its header); a setting
# is written in that host only to change it. templates/TEMPLATE.nix shows them
# all in place.
#
# ---- modules/server/agent ----------------------------------------------
# The model and tools shared by the assistant room and the voice service
# services.agent.apiKey = config.services.cliproxyapi.apiKey;  # Bearer key for endpoint: the key CLIProxyAPI's clients send
# services.agent.endpoint = "http://127.0.0.1:${cliproxyapi port}/v1/chat/completions";  # OpenAI-style chat API the agent asks: this host's CLIProxyAPI
# services.agent.historyTurns = 12;                       # Exchanges a conversation remembers
# services.agent.httpTimeout = 600;                       # Seconds one model round may take (xhigh thinking takes a while)
# services.agent.maxSteps = 16;                           # Most model rounds for one question
# services.agent.maxTokens = 32000;                       # Longest answer of one model round, thinking included
# services.agent.model = "claude-haiku-5-5(xhigh)";       # Model that answers and calls the tools
# services.agent.prompt = "You are the user's home assistant. Now is {datetime}. Answer in the\nuser's language, briefly. Use the tools to find things out and to do\nthings; never say something is done unless a tool's answer says so.\n";  # The agent's system prompt; {datetime} is the time of each question.…
#
# ---- modules/server/agent-tools ----------------------------------------
# The tools the agent can use (an MCP server)
# services.agentTools.address = …;                        # Address the tool server listens on: this machine's Tailscale address
# services.agentTools.github.column = null;               # Board column a new issue goes to when the user names none
# services.agentTools.github.enable = true when `github.token` holds a token;  # Offer the GitHub tools, github_issues and github_cli (gh)
# services.agentTools.github.owners = [ ];                # Accounts whose repositories are the user's; empty: the token's own account
# services.agentTools.github.progress = "Waiting";        # Progress a new issue starts with, unless the user names another
# services.agentTools.github.progressField = "Progress";  # The board field that says how far an issue is
# services.agentTools.github.token = "";                  # GitHub token the GitHub tools act with: a classic token with the repo and…
# services.agentTools.port = 8012;                        # Port the tool server listens on
# services.agentTools.searxngUrl = "";                    # A SearXNG to search with first, if you run one
# services.agentTools.tools = { };                        # Switch single tools off (or back on) by name
# services.agentTools.transcribe.token = <the voice service's token>;  # Access key for url, when it wants one
# services.agentTools.transcribe.url = <the voice service's /v1/transcribe, when the host runs it>;  # Where voice messages and other recordings are turned into text
# services.agentTools.vision.apiKey = config.services.cliproxyapi.apiKey;  # Key for the vision model's API (CLIProxyAPI's client key); empty: pictures…
# services.agentTools.vision.model = "claude-haiku-5-5(low)";  # Model that reads pictures
# services.agentTools.vision.url = "http://127.0.0.1:${cliproxyapi port}/v1";  # OpenAI-style API (base URL) of the model that reads pictures
# services.agentTools.weatherLocation = "Istanbul";       # Where the weather is for when no place is named
#
# ---- modules/server/anythingllm ----------------------------------------
# A web app for chatting with AI models; the bots here ask it
# services.anythingllm.address = …;                       # This machine's Tailscale address, where other modules reach AnythingLLM's…
# services.anythingllm.apiKey = "";                       # API key the other modules use to ask AnythingLLM questions
# services.anythingllm.dataPath = "/var/lib/anythingllm";  # Folder where AnythingLLM keeps its data
# services.anythingllm.image = "mintplexlabs/anythingllm:latest";  # Container image
# services.anythingllm.jwtSecret = …;                     # Secret AnythingLLM signs its logins with (JWT_SECRET)
# services.anythingllm.mcpServers = { };                  # MCP tool servers AnythingLLM's @agent can use, by name
#   each named entry has:
#     tokenFile = null;                                   # File holding the bearer token, read when the list is written
#     type = "streamable";                                # MCP transport: streamable HTTP (current) or SSE (older servers)
#     url = …;                                            # Where the server answers, as AnythingLLM's container reaches it
# services.anythingllm.openFirewall = true;               # Open port in the firewall
# services.anythingllm.openrouterApiKey = "";             # OpenRouter API key, so workspaces can use models from openrouter.ai
# services.anythingllm.port = 8010;                       # Host port AnythingLLM's web UI is published on
# services.anythingllm.sigKey = …;                        # Passphrase AnythingLLM encrypts what it keeps with (SIG_KEY)
# services.anythingllm.sigSalt = …;                       # Salt for that passphrase (SIG_SALT)
# services.anythingllm.skillSelection = false;            # Let AnythingLLM pick which tools @agent sees for each question
# services.anythingllm.user = …;                          # The user AnythingLLM's folders belong to, who may also use docker without…
# services.anythingllm.workspaces = { };                  # Workspaces to create and keep up to date, keyed by slug
#   each named entry has:
#     agentModel = null;                                  # Which model runs @agent in this workspace (agentModel)
#     agentProvider = null;                               # Which AI provider runs @agent in this workspace (agentProvider)
#     chatMode = "chat";                                  # How the workspace answers: "chat", "query" or "automatic"
#     historyMessages = 0;                                # Earlier messages AnythingLLM adds to a request (openAiHistory)
#     model = null;                                       # Which AI model answers in this workspace (its chatModel)
#     prompt = "";                                        # The workspace's own system prompt (openAiPrompt)
#     temperature = null;                                 # How random the answers are (openAiTemp)
#
# ---- modules/server/assistant ------------------------------------------
# A Matrix room where you ask the agent for anything
# services.assistant.allowedSenders = [ "@${admin}:${serverName}" ];  # Full Matrix IDs whose messages are acted on
# services.assistant.attachmentWait = 20;                 # Seconds a photo or file waits for the message that comes with it
# services.assistant.login = "assistant";                 # Matrix user name the bot posts as (the part before the colon)
# services.assistant.password = "";                       # Password of the bot's Matrix account (login)
# services.assistant.prefix = "";                         # Only act on messages that start with this text
# services.assistant.rooms = [ "assistant" ];             # Rooms to answer in, by name
# services.assistant.user = …;                            # The user the assistant (and its reminders, reminders.nix) runs as, who…
#
# ---- modules/server/assistant/reminders.nix ----------------------------
# Tomorrow's events, posted in Matrix the evening before
# services.assistant.reminders.calendars = [ config.services.nextcloud.agentTools.defaultCalendar ];  # Calendars whose events are reminded the evening before, by name
# services.assistant.reminders.room = "Reminders";        # Name of the room the reminders are posted in
# services.assistant.reminders.time = "21:00";            # When the next day's events are posted, as HH:MM on the evening before
#
# ---- modules/server/cliproxyapi ----------------------------------------
# The Claude and ChatGPT subscriptions as an OpenAI-, Claude- and Gemini-style API, with tool calls
# services.cliproxyapi.apiKey = "";                       # Key CLIProxyAPI's clients must send (Authorization: Bearer <key> or…
# services.cliproxyapi.managementKey = "";                # Password of the web panel (/management.html), where the logins are made;…
# services.cliproxyapi.selfCheck = true;                  # Ask a model a sum through CLIProxyAPI after each change
#
# ---- modules/server/deemix ---------------------------------------------
# A web app that downloads music from Deezer
# services.deemix.dataPath = "/var/lib/deemix";           # Folder where Deemix keeps its settings (under config/)
# services.deemix.image = "ghcr.io/bambanah/deemix:latest";  # Container image
# services.deemix.musicPath = "/var/lib/deemix/downloads";  # Folder Deemix downloads music into
# services.deemix.openFirewall = true;                    # Open port in the firewall
# services.deemix.port = 8004;                            # Host port Deemix's web UI is published on
# services.deemix.user = …;                               # The user Deemix's folders belong to, who may also use docker without sudo:…
#
# ---- modules/server/focalboard -----------------------------------------
# A web board for projects: cards in columns, like Trello
# services.focalboard.dataPath = "/var/lib/focalboard";   # Folder where Focalboard keeps its data
# services.focalboard.image = "mattermost/focalboard:latest";  # Container image
# services.focalboard.openFirewall = true;                # Open port in the firewall
# services.focalboard.port = 8007;                        # Host port Focalboard's web UI is published on
# services.focalboard.user = …;                           # The user Focalboard's folders belong to, who may also use docker without…
#
# ---- modules/server/freshrss -------------------------------------------
# A web RSS reader, using the NixOS FreshRSS service
# services.freshrss.address = …;                          # This machine's Tailscale address: nginx serves FreshRSS there, and it is…
# services.freshrss.admin.password = …;                   # Password of that user
# services.freshrss.admin.username = …;                   # Name of FreshRSS's first user, its admin
# services.freshrss.dataPath = "/var/lib/freshrss";       # Folder where FreshRSS keeps its data
# services.freshrss.owner = …;                            # The user FreshRSS's data folder belongs to: the machine's main user
# services.freshrss.port = 8002;                          # Host port FreshRSS is served on
#
# ---- modules/server/karakeep -------------------------------------------
# A web app that saves bookmarks and keeps a copy of each page
# services.karakeep.address = …;                          # This machine's Tailscale address, Karakeep's own address in its links…
# services.karakeep.apiKey = "";                          # Karakeep API key, for what files into it: rss.nix and the Matrix link…
# services.karakeep.chromeImage = "ghcr.io/karakeep-app/karakeep-chrome:release";  # Headless Chrome image used to fetch and save pages
# services.karakeep.dataPath = "/var/lib/karakeep";       # Folder where Karakeep keeps its data
# services.karakeep.image = "ghcr.io/karakeep-app/karakeep:release";  # Container image for the app
# services.karakeep.meiliMasterKey = …;                   # Master key of the Meilisearch search index (MEILI_MASTER_KEY)
# services.karakeep.meilisearchImage = "getmeili/meilisearch:v1.13.3";  # Image for the full-text search index
# services.karakeep.nextauthSecret = …;                   # Secret Karakeep signs its logins with (NEXTAUTH_SECRET)
# services.karakeep.openFirewall = true;                  # Open port in the firewall
# services.karakeep.port = 8005;                          # Host port Karakeep's web UI is published on
# services.karakeep.user = …;                             # The user Karakeep's folders belong to, who may also use docker without…
#
# ---- modules/server/karakeep/rss.nix -----------------------------------
# Files new RSS feed entries into Karakeep, tagged by feed
# services.karakeep.rss.apiKey = config.services.karakeep.apiKey;  # Karakeep API key: services.karakeep.apiKey unless set
# services.karakeep.rss.feedGroups = { };                 # Feed groups, by name: each a set of feed name to URL. lists picks the…
# services.karakeep.rss.feeds = <the feeds of every list named in `lists`>;  # Feeds to follow, as name to URL
# services.karakeep.rss.fileInto = "tag";                 # Where a feed's entries go: tags, a list, or both
# services.karakeep.rss.groupTags = true;                 # Also tag each entry with the group its feed is in
# services.karakeep.rss.httpTimeout = 60;                 # Seconds to allow each Karakeep request
# services.karakeep.rss.initialItems = 10;                # Newest entries to take from a feed the first time it is seen
# services.karakeep.rss.intervalSeconds = 900;            # Seconds to wait between passes over every feed
# services.karakeep.rss.karakeepUrl = "http://127.0.0.1:${karakeep.port}";  # Base URL of the Karakeep instance to file into
# services.karakeep.rss.listPrefix = "rss: ";             # Text put before a feed's name to make its list name
# services.karakeep.rss.lists = [ ];                      # Feed groups from feedGroups to follow, by name
# services.karakeep.rss.migrateLists = false;             # Tag the bookmarks in the old per-feed lists, once
# services.karakeep.rss.tagPrefix = "rss: ";              # Text put before a feed's (or group's) name to make its tag
#
# ---- modules/server/kdeconnect -----------------------------------------
# A KDE Connect link to the phones, on a server with no screen
# services.kdeconnect.autoPair.enable = true;             # Pair with every allowed phone and tablet without a screen to accept on
# services.kdeconnect.autoPair.networks = [ "100.64.0.0/10" "fd7a:115c:a1e0::/48" ];  # Networks a phone must be linked from to be paired automatically
# services.kdeconnect.autoPair.plugins = [ "kdeconnect_sms" "kdeconnect_ping" "kdeconnect_battery" "kdeconnect_connectivity_report" ];  # The only plugins left on for a phone paired automatically
# services.kdeconnect.autoPair.requestEveryHours = 24;    # How often to ask a phone in reach that is not paired, in hours
# services.kdeconnect.autoPair.types = [ "phone" "tablet" ];  # KDE Connect device types that are paired
# services.kdeconnect.customDevices = …;                  # Addresses to contact directly instead of waiting to find them: the phones'…
# services.kdeconnect.dataPath = "/var/lib/kdeconnect";   # Folder for this daemon's config, data and cache
# services.kdeconnect.deviceName = config.networking.hostName;  # Name shown for this machine in the phone's device list
# services.kdeconnect.identity = null;                    # This machine's KDE Connect identity and paired devices
# services.kdeconnect.openFirewall = true;                # Open the KDE Connect port range (1714-1764, TCP and UDP)
# services.kdeconnect.package = pkgs.kdePackages.kdeconnect-kde;  # KDE Connect package providing kdeconnectd
# services.kdeconnect.reconnectSeconds = 20;              # How often to check that the phones are linked, in seconds
# services.kdeconnect.user = …;                           # The user KDE Connect runs as, who also owns its folders: the machine's…
#
# ---- modules/server/mailserver -----------------------------------------
# Your own mail server, for addresses on your domains
# services.mailserver.accounts = { };                     # Every mailbox: its address (also the login) and password hash
#   each named entry has:
#     aliases = [ ];                                      # More addresses delivered to this one, which it may also send as
#     hashedPassword = …;                                 # The password's hash, never the password: mkpasswd -s (yescrypt)
#     quota = null;                                       # How much mail this address may keep; null is no limit
#     sendOnly = false;                                   # Only sends: mail to it is refused (a noreply@ address)
# services.mailserver.acme = <true, unless a domain or hostName is a placeholder (example.com, .test, …)>;  # Get the certificate from Let's Encrypt (HTTP-01 on port 80)
# services.mailserver.aliases = { };                      # Addresses delivered to one or more of the accounts, which may send as…
# services.mailserver.autoconfig = true;                  # Answer the mail apps' setup question at autoconfig.<domain>
# services.mailserver.domains = [ ];                      # The domains this machine takes mail for
# services.mailserver.forwards = { };                     # Addresses whose mail is passed on, to any address (here or elsewhere)
# services.mailserver.hostName = "mail.<first domain>";   # The server's own name: how it greets other mail servers
# services.mailserver.publicInterface = null;             # The network card that faces the internet
# services.mailserver.relayDomains = { };                 # Domains whose mail another program here takes, not a mailbox
#   each named entry has:
#     mx = "mail.<the mail domain it is under>", else hostName;  # The name its MX record points at
#     transport = …;                                      # Where Postfix hands the domain's mail (transport(5)): a program on this…
#     web = false;                                        # The domain is a web page here too. mail-dns then lists its A record
# services.mailserver.webmail = true;                     # Roundcube, the webmail, at https://<hostName>
#
# ---- modules/server/metabase -------------------------------------------
# A web app for charts and dashboards over your databases
# services.metabase.dataPath = "/var/lib/metabase";       # Folder mounted into the Metabase container as /data
# services.metabase.image = "metabase/metabase:latest";   # Container image
# services.metabase.port = 8015;                          # Host port Metabase's web UI is published on
# services.metabase.user = …;                             # The user Metabase's folders belong to, who may also use docker without…
#
# ---- modules/server/music-gateway --------------------------------------
# Navidrome and MusicBrainz search over Tailscale
# services.music-gateway.httpsPort = 4534;                # Tailscale Serve HTTPS port for OpenSubsonic clients
# services.music-gateway.library = "/mnt/local-storage-ssd/Musics";  # Music directory immediately below a dedicated mount with Artists and…
# services.music-gateway.requestUsers = [ ];              # Navidrome logins allowed to search MusicBrainz and request missing tracks
# services.music-gateway.user = …;                        # Library owner who runs the isolated Storage Manager worker
#
# ---- modules/server/n8n ------------------------------------------------
# A web app for building automations ("workflows")
# services.n8n.address = …;                               # This machine's Tailscale address: n8n and its nginx proxy listen there
# services.n8n.admin.password = …;                        # Password of n8n's login (basic auth)
# services.n8n.admin.username = …;                        # User name of n8n's login (basic auth)
# services.n8n.port = 8003;                               # Host port the n8n nginx proxy listens on
#
# ---- modules/server/netdata --------------------------------------------
# Live charts of this machine: CPU, memory, disks, containers
# services.netdata.dataPath = "/var/lib/netdata";         # Folder where Netdata keeps its data
# services.netdata.image = "netdata/netdata:v2.11.0";     # Container image
# services.netdata.openFirewall = true;                   # Open port in the firewall
# services.netdata.owner = …;                             # The user Netdata's folders belong to, who may also use docker without…
# services.netdata.port = 19999;                          # Port of the Netdata dashboard, for the firewall rule
#
# ---- modules/server/nextcloud ------------------------------------------
# Your own cloud: files, calendars, contacts and tasks
# services.nextcloud.address = …;                         # This machine's Tailscale address: a name Nextcloud may be reached by, and…
# services.nextcloud.admin.password = …;                  # Password of the admin account
# services.nextcloud.admin.username = …;                  # Name of the admin account, made on first install
# services.nextcloud.dataPath = "/var/lib/nextcloud";     # Folder for Nextcloud's own state
# services.nextcloud.database.name = …;                   # Name of Nextcloud's Postgres database
# services.nextcloud.database.password = …;               # Password of that database user
# services.nextcloud.database.user = …;                   # User Nextcloud logs in to its Postgres database as
# services.nextcloud.domains = [ ];                       # Extra host names Nextcloud may be reached at
# services.nextcloud.image = "nextcloud:32-apache";       # Container image, shared by the app and cron containers
# services.nextcloud.openFirewall = true;                 # Open port in the firewall
# services.nextcloud.port = 8012;                         # Host port Nextcloud is published on
# services.nextcloud.postgresImage = "postgres:16-alpine";  # Image for the database container
# services.nextcloud.redisImage = "redis:7-alpine";       # Image for the cache and file-locking container
# services.nextcloud.user = …;                            # The user Nextcloud's folders belong to, who may also use docker without…
# services.nextcloud.users = { };                         # Nextcloud accounts to set up, keyed by Nextcloud user ID
#   each named entry has:
#     isAdmin = false;                                    # Add this user to the admin group when the account is created
#     password = null;                                    # Password to create this account with
#     storageExclude = [ ];                               # Paths inside this user's files to hide from Nextcloud
#     storageMounts = { };                                # Host folders to show inside this user's files, as name -> path
#     storageRoot = null;                                 # Host folder shown as this user's whole Nextcloud files area
#
# ---- modules/server/nextcloud/agent-tools.nix --------------------------
# Nextcloud as tools for the agent
# services.nextcloud.agentTools.account = "admin";        # Nextcloud user the tools act as
# services.nextcloud.agentTools.defaultCalendar = "Reminders";  # Calendar a new event goes to when the user names none
# services.nextcloud.agentTools.defaultTaskList = "Main";  # Task list a new task goes to when the user names none
# services.nextcloud.agentTools.password = "";            # Password the tools log in to Nextcloud with: account's, or an app password…
# services.nextcloud.agentTools.shellTasksUser = null;    # Local user allowed to forward the private task socket to OpenShell
# services.nextcloud.agentTools.tools.calendar = true;    # Offer the calendar tool
# services.nextcloud.agentTools.tools.cloud_api = true;   # Offer the cloud_api tool
# services.nextcloud.agentTools.tools.cloud_files = true;  # Offer the cloud_files tool
# services.nextcloud.agentTools.tools.cloud_search = true;  # Offer the cloud_search tool
# services.nextcloud.agentTools.tools.contacts = true;    # Offer the contacts tool
# services.nextcloud.agentTools.tools.tasks = true;       # Offer the tasks tool
# services.nextcloud.agentTools.url = "http://${config.services.nextcloud.address}:${config.services.nextcloud.port}";  # Root URL of the Nextcloud to act on (no /remote.php)
# services.nextcloud.agentTools.username = config.services.nextcloud.agentTools.account;  # Name the tools log in to Nextcloud with; account when not set
#
# ---- modules/server/nocodb ---------------------------------------------
# A web app that shows a database as spreadsheets you can edit
# services.nocodb.address = …;                            # This machine's Tailscale address, NocoDB's own address in its links…
# services.nocodb.admin.email = …;                        # Address of NocoDB's super-admin, its login
# services.nocodb.admin.password = …;                     # Password of the super-admin: 8 characters at least, with an uppercase…
# services.nocodb.authJwtSecret = …;                      # Secret NocoDB signs its logins with (NC_AUTH_JWT_SECRET)
# services.nocodb.dataPath = "/var/lib/nocodb";           # Folder where NocoDB keeps its data
# services.nocodb.database.name = …;                      # Name of NocoDB's Postgres database (its metadata)
# services.nocodb.database.password = …;                  # Password of that database user; URL-safe, as it goes into NC_DB as it is
# services.nocodb.database.user = …;                      # User NocoDB logs in to its Postgres database as
# services.nocodb.image = "nocodb/nocodb:2026.08.1";      # Container image, shared by the app and the worker
# services.nocodb.openFirewall = true;                    # Open port in the firewall
# services.nocodb.port = 8013;                            # Host port NocoDB's web UI is published on
# services.nocodb.postgresImage = "postgres:17-alpine";   # Image for the metadata database container
# services.nocodb.redisImage = "redis:7-alpine";          # Image for the cache container
# services.nocodb.user = …;                               # The user NocoDB's folders belong to, who may also use docker without sudo:…
#
# ---- modules/server/ntfy -----------------------------------------------
# A push notification server, and the Matrix push gateway for phones
# services.ntfy.baseUrl = …;                              # Address the phone uses to reach this ntfy
# services.ntfy.behindProxy = config.services.ntfy.tailscaleServe;  # Trust the client address a proxy passes on (X-Forwarded-For)
# services.ntfy.dataPath = "/var/lib/ntfy";               # Folder where ntfy keeps its data: the message cache and attachments
# services.ntfy.image = "binwiederhier/ntfy:v2.28.0";     # Container image
# services.ntfy.openFirewall = true;                      # Open port in the firewall
# services.ntfy.port = 8018;                              # Host port ntfy's web UI is published on
# services.ntfy.tailscaleServe = false;                   # Publish ntfy over HTTPS on the tailnet with tailscale serve
# services.ntfy.tailscaleServePort = 8443;                # HTTPS port for tailscale serve
# services.ntfy.user = …;                                 # The user ntfy's folders belong to, who may also use docker without sudo:…
#
# ---- modules/server/ollama ---------------------------------------------
# Runs AI language models on this machine, for AnythingLLM
# services.ollama.maxLoadedModels = 1;                    # How many models may sit in memory at once
# services.ollama.openOnDocker = true;                    # Open the port on the docker0 bridge, so containers can reach it
# services.ollama.parallel = 1;                           # How many requests one model answers at the same time
#
# ---- modules/server/openshell ------------------------------------------
# Claude Code and Codex on the subscriptions, in locked-down sandboxes
# services.openshell.address = …;                         # This machine's Tailscale address, which the gateway's certificate names
# services.openshell.allowDriverConfig = false;           # Let a sandbox mount a Docker volume (sandbox create --driver-config-json)
# services.openshell.claudePackage = pkgs-unstable.claude-code;  # Claude Code in the sandbox image
# services.openshell.codexModel = "gpt-6.3-astra";        # The model Codex starts with in a sandbox: one CLIProxyAPI lists. codex -m…
# services.openshell.codexPackage = pkgs-unstable.codex;  # Codex in the sandbox image
# services.openshell.dataPath = "/var/lib/openshell";     # Folder where the gateway keeps its state, readable by root only.…
# services.openshell.dnsName = …;                         # This machine's MagicDNS name, which the gateway's certificate names
# services.openshell.port = 8016;                         # Port the gateway answers on; openshell connects here
# services.openshell.sandboxPackages = [ … ];             # Programs in the sandbox image besides Claude Code and Codex
# services.openshell.selfCheck = true;                    # Check Claude Code and Codex in the background after gateway setup
# services.openshell.shells = [ ];                        # Independent sandboxes to start on this machine at boot
#   each entry has:
#     agentInstructions = "";                             # Additional instructions for Codex and Claude in this shell's managed homes
#     command = [ ];                                      # Long-running program and arguments
#     environment = { };                                  # Literal, non-secret variables supplied to OpenShell
#     name = …;                                           # Unique sandbox name, up to 19 lowercase letters, digits and single hyphens
#     network = false;                                    # Turn on access to the host's HTTP and SOCKS proxy
#     packages = [ ];                                     # Extra programs with their supported settings and OpenShell sign-ins
#     paths = [ ];                                        # Host files and directories to share with this sandbox
#       paths.optional = false;                           # Skip this share if its source is missing at startup
#       paths.readOnly = true;                            # Prevent writes to the host path
#       paths.source = …;                                 # Existing host path, absolute or starting with ~/ for the OpenShell user
#       paths.target = …;                                 # Location of this share below /sandbox
#     providers = [ ];                                    # Additional OpenShell providers to attach by name
#     readOnlySkills = false;                             # Mount all skills (true) or the listed skills read-only from the Nix store
#     skills = [ ];                                       # Skill directories to share for editing with other shells on this machine
# services.openshell.sshClipboardClients = { };           # Wayland desktops for pasting images over SSH in Matrix and project shells
# services.openshell.user = …;                            # The main user, who gets the gateway's client certificate
#
# ---- modules/server/oracle ---------------------------------------------
# Scheduled AI reports, posted into Matrix rooms
# services.oracle.apiKey = config.services.cliproxyapi.apiKey;  # API key sent to endpoint
# services.oracle.endpoint = "http://127.0.0.1:${cliproxyapi port}/v1/chat/completions";  # Full URL of the OpenAI-style chat API that writes the reports
# services.oracle.httpTimeout = 3600;                     # Seconds to wait for a model to answer
# services.oracle.login = "oracle";                       # Matrix user name the bot posts as (the part before the colon)
# services.oracle.maxInputChars = 60000;                  # Most characters of a command's output passed to the model
# services.oracle.model = "claude-haiku-5-5";             # Model for tasks that name none
# services.oracle.password = "";                          # Password of the bot's Matrix account (login)
# services.oracle.separator = "────────────────────";     # Written between a report's title and its body
# services.oracle.tasks = [ ];                            # Reports to make, each on its own schedule
#   each entry has:
#     command = …;                                        # Shell command whose output the model is shown
#     commandTimeout = 120;                               # Seconds the collecting command may take
#     enable = true;                                      # Run this task
#     interval = "";                                      # How often to run, as a systemd time span: "1d", "1M", "12h"
#     keep = "tail";                                      # Which end of long output to keep: "head" or "tail"
#     maxInputChars = null;                               # Output limit for this task; null uses the top-level one
#     model = null;                                       # Model for this task, or null for the default
#     name = …;                                           # Short name, unique across tasks
#     onCalendar = "";                                    # When to run, as a systemd calendar time
#     packages = [ ];                                     # Extra packages on this task's PATH
#     prompt = …;                                         # What to ask about the output
#     room = …;                                           # Name of the room to report into
#     title = "";                                         # Heading put above the answer
# services.oracle.user = …;                               # The user the oracle runs as, who also owns its folders: the machine's main…
#
# ---- modules/server/planner --------------------------------------------
# Turn Matrix room updates into Nextcloud events and tasks in OpenShell
# services.planner.calendar = "Main";                     # Nextcloud calendar for scheduled events
# services.planner.intervalSeconds = 60;                  # Seconds between checks for changes to Nextcloud tasks
# services.planner.linkRooms = [ ];                       # Matrix room IDs whose messages and link previews the planner reads
# services.planner.personalList = "Main";                 # Nextcloud list for exams, assignments and personal tasks
# services.planner.projectList = "Project";               # Nextcloud list for project tasks
# services.planner.projectTags = [ ];                     # Additional project names to use as tags
# services.planner.projectsFolder = null;                 # Nextcloud folder whose immediate directory names supply project tags
#
# ---- modules/server/rsshub ---------------------------------------------
# RSS feeds for sites that have none (RSSHub)
# services.rsshub.browser = false;                        # Use the image with a Chromium browser inside
# services.rsshub.cacheSeconds = 600;                     # How long a fetched feed is kept and served again, in seconds
# services.rsshub.environment = { };                      # More settings for RSSHub, as environment variables
# services.rsshub.image = "diygod/rsshub:2026-10-07" (with "chromium-bundled-" before the date when browser is on);  # Container image, pinned to a dated build
# services.rsshub.port = 8014;                            # Port RSSHub answers on
# services.rsshub.user = …;                               # The user who may use docker without sudo, to manage RSSHub's container:…
#
# ---- modules/server/simplelogin ----------------------------------------
# Email aliases: a new address for every site, all reaching your mailbox
# services.simplelogin.adminEmail = <the first address in `users`>;  # Where SimpleLogin's own warnings go
# services.simplelogin.domain = null;                     # The alias domain, also the web page's name
# services.simplelogin.image = <from secrets>;            # SimpleLogin's image, pinned by digest
# services.simplelogin.users = { };                       # The accounts, by address (its mailbox, also its login), each with its…
#
# ---- modules/server/social ---------------------------------------------
# List what still needs your answer in Nextcloud Tasks
# services.social.accountsFile = …;                       # Private JSON file with the Nextcloud, mail, GitHub, GitLab and other accounts
# services.social.interval = 60;                          # Seconds between checks
# services.social.listName = "response";                  # Nextcloud task list to create or reuse
# services.social.mailboxes = [ ];                        # Mailboxes to follow, each by alias, address or the part before the @
# services.social.matrixSessionFile = null;               # Matrix session file, to notice mail replies sent from Postmoogle rooms
# services.social.skipAutomaticMail = true;               # Leave out newsletters, receipts and other mail sent by programs
#
# ---- modules/server/stemdeck -------------------------------------------
# Splits songs into vocals, drums, bass and more, in the browser
# services.stemdeck.cachePath = "/var/cache/stemdeck";    # Folder for the Demucs model files (about 170 MB)
# services.stemdeck.dataPath = "/var/lib/stemdeck";       # Folder for the library: each job's song and its stems
# services.stemdeck.device = "auto";                      # Which processor Demucs runs on
# services.stemdeck.image = "ghcr.io/stemdeckapp/stemdeck:0.17.2";  # Container image, pinned to a release
# services.stemdeck.jobTtlSeconds = 0;                    # How long finished jobs stay on disk, in seconds
# services.stemdeck.maxDurationSec = 1200;                # Longest track accepted, in seconds
# services.stemdeck.maxPendingJobs = 3;                   # How many jobs may wait before new ones are refused with a 503
# services.stemdeck.model = "htdemucs_6s";                # Demucs model
# services.stemdeck.openFirewall = true;                  # Open port in the firewall
# services.stemdeck.port = 8011;                          # Host port stemdeck's web UI is published on
# services.stemdeck.tailscaleServe = false;               # Publish over HTTPS on the tailnet with tailscale serve
# services.stemdeck.tailscaleServePort = 10000;           # HTTPS port for tailscale serve
# services.stemdeck.useGpu = false;                       # Give the container the NVIDIA GPU
# services.stemdeck.user = …;                             # The user StemDeck's folders belong to, who may also use docker without…
#
# ---- modules/server/superproductivity ----------------------------------
# A to-do list and time tracker in the browser
# services.superproductivity.dataPath = "/var/lib/superproductivity";  # Folder mounted into the Super Productivity container as /data
# services.superproductivity.image = "johannesjo/super-productivity:latest";  # Container image
# services.superproductivity.openFirewall = true;         # Open port in the firewall
# services.superproductivity.port = 8018;                 # Host port Super Productivity's web UI is published on
# services.superproductivity.user = …;                    # The user Super Productivity's folders belong to, who may also use docker…
#
# ---- modules/server/synapse --------------------------------------------
# The Matrix homeserver that every bridge here plugs into
# services.synapse.address = …;                           # This machine's Tailscale address: Synapse and the bridges reach each other…
# services.synapse.admin.password = …;                    # Password of Synapse's admin account
# services.synapse.admin.username = …;                    # User name of Synapse's admin account, without the @ or :server part
# services.synapse.containerDns = [ "8.8.8.8" "9.9.9.9" ];  # DNS servers for Synapse and its bridge containers
# services.synapse.containerHttpsAddress = "172.17.0.1";  # Address where containers reach Synapse's HTTPS (tailscaleServe) by its…
# services.synapse.dataPath = "/var/lib/synapse";         # Folder where Synapse keeps its data
# services.synapse.database.name = …;                     # Name of Synapse's Postgres database
# services.synapse.database.password = …;                 # Password of that database user
# services.synapse.database.user = …;                     # User Synapse logs in to its Postgres database as
# services.synapse.dnsName = …;                           # This machine's MagicDNS name: a publicBaseUrl on it is mapped inside every…
# services.synapse.extraUsers = [ ];                      # Extra accounts to create on first start, for bots on other machines
#   each entry has:
#     login = …;                                          # User name of the account, without the @ or :server part
#     password = …;                                       # Its password, from the vault
# services.synapse.formSecret = …;                        # Key Synapse signs the values of its web forms with (form_secret)
# services.synapse.image = "matrixdotorg/synapse:v1.159.0";  # Synapse container image, pinned
# services.synapse.ipRangeWhitelist = <the tailnet plus the Docker bridge address for a shared ntfy gateway>;  # Private address ranges Synapse may still connect to
# services.synapse.macaroonSecretKey = …;                 # Key Synapse signs its tokens with (macaroon_secret_key)
# services.synapse.openFirewall = true;                   # Open port in the firewall
# services.synapse.port = 8008;                           # Host port for Synapse's client and federation API
# services.synapse.postgresImage = "postgres:16-alpine";  # Image for the Synapse database container
# services.synapse.publicBaseUrl = "http://${address}:${port}";  # The URL clients connect to (point Element here)
# services.synapse.registrationSharedSecret = …;          # Shared secret that lets register_new_matrix_user make accounts
# services.synapse.serverName = "";                       # Server name: the part after the colon in @user:example.com
# services.synapse.tailscaleServe = false;                # Serve Synapse over HTTPS on the tailnet with tailscale serve
# services.synapse.user = …;                              # The user Synapse's folders belong to, who may also use docker without…
#
# ---- modules/server/synapse/agent-tools.nix ----------------------------
# The user's chats as tools for the agent
# services.synapse.agentTools.autoJoin = [ the assistant musicBot ];  # Bots whose invitations the user's account accepts, as Matrix IDs or logins
# services.synapse.agentTools.feedKinds = [ "github" "rss" "logs" "ai-models" ];  # Kinds of rooms that are feeds, not people
# services.synapse.agentTools.kinds = <one pattern per bridge, from its login and userPrefix options>;  # Which bridge a room belongs to, as a pattern on its users' IDs
# services.synapse.agentTools.musicBot = null;            # The music room bot (storage-manager's music.room), as a login or Matrix ID
# services.synapse.agentTools.ownBots = <the assistant, musicBot, the log room's bot and the room analyzer>;  # This server's own bots, as Matrix IDs or logins
# services.synapse.agentTools.tools.chat_file = true;     # Offer the chat_file tool
# services.synapse.agentTools.tools.chat_mark_read = true;  # Offer the chat_mark_read tool
# services.synapse.agentTools.tools.chat_messages = true;  # Offer the chat_messages tool
# services.synapse.agentTools.tools.chat_rooms = true;    # Offer the chat_rooms tool
# services.synapse.agentTools.tools.chat_send = true;     # Offer the chat_send tool
# services.synapse.agentTools.tools.email_send = true;    # Offer the email_send tool
# services.synapse.agentTools.tools.music = true;         # Offer the music tool
#
# ---- modules/server/synapse/artificial-analysis.nix --------------------
# Every new AI model Artificial Analysis lists, one
# services.synapse.bridges.artificialAnalysis.apiKey = "";  # Artificial Analysis API key: a free one from…
# services.synapse.bridges.artificialAnalysis.displayName = "AI models";  # Name the bridge's user shows in the room
# services.synapse.bridges.artificialAnalysis.followDays = 7;  # Days a message is kept up to date as Artificial Analysis fills in numbers
# services.synapse.bridges.artificialAnalysis.initialModels = 3;  # How many of the newest language models to post on the very first check
# services.synapse.bridges.artificialAnalysis.intervalSeconds = 10800;  # Seconds between checks of the language model list
# services.synapse.bridges.artificialAnalysis.login = "aimodels";  # Matrix user name the bridge logs in as
# services.synapse.bridges.artificialAnalysis.media = [ ];  # Other kinds of models to post too, with their arena scores
# services.synapse.bridges.artificialAnalysis.mediaIntervalSeconds = 86400;  # Seconds between checks of each media list
# services.synapse.bridges.artificialAnalysis.owners = [ the admin user ];  # Matrix users invited to the room, as admins
# services.synapse.bridges.artificialAnalysis.password = "";  # Password of the bridge's Matrix user (login)
# services.synapse.bridges.artificialAnalysis.roomName = "AI models";  # Name of the room the models are posted in
# services.synapse.bridges.artificialAnalysis.scoreWaitHours = 72;  # Hours a new language model with no Intelligence score waits for one
#
# ---- modules/server/synapse/discord.nix --------------------------------
# The mautrix-discord bridge: your Discord DMs and servers as Matrix
# services.synapse.bridges.discord.image = "dock.mau.dev/mautrix/discord:v0.7.7";  # Container image, from mautrix's own registry (dock.mau.dev)
# services.synapse.bridges.discord.proxy = <services.dpi-proxy.url when the dpi-proxy module is imported, else null>;  # Proxy for every connection the bridge makes to Discord
#
# ---- modules/server/synapse/github.nix ---------------------------------
# Posts news from GitHub repositories and GitLab projects into
# services.synapse.bridges.github.avatars = true;         # Give each repository's user the owner's GitHub picture
# services.synapse.bridges.github.defaults = { };         # What a repository watches when it does not say
#   each named entry has:
#     comments = false;                                   # Post comments on issues and pull requests
#     commits = false;                                    # Post new commits: true for the default branch, or a branch name
#     issues = false;                                     # Post new issues
#     merges = false;                                     # Post merged pull requests
#     pulls = false;                                      # Post new pull requests
#     releases = true;                                    # Post new releases
#     reviews = false;                                    # Post comments on the code of pull requests
#     stars = false;                                      # Post new stars
#     tags = false;                                       # Post new tags
# services.synapse.bridges.github.fetchTimeout = 30;      # Seconds to wait for one answer from GitHub
# services.synapse.bridges.github.follow = [ ];           # Single pull requests, merge requests and issues to follow closely, as links
# services.synapse.bridges.github.gitlab.defaults = { };  # What a GitLab project watches when it does not say
#   each named entry has:
#     branchPipelines = false;                            # Post the pipelines of the default branch (true) or of the branch named
#     comments = true;                                    # Post comments on the watched merge requests (and issues)
#     issues = false;                                     # Post issues opened, closed and reopened
#     mergeRequests = true;                               # Post merge requests opened, marked ready, merged, closed and reopened
#     pipelines = true;                                   # Post when a pipeline of an open merge request passes, fails or is canceled
# services.synapse.bridges.github.gitlab.host = "gitlab.com";  # GitLab instance a project without a link of its own is on
# services.synapse.bridges.github.gitlab.projects = [ ];  # GitLab projects to watch, each posting as its own Matrix user
#   each entry has:
#     author = null;                                      # Only the merge requests (and issues) this GitLab user opened
#     branchPipelines = null;                             # Post the pipelines of the default branch (true) or of the branch named
#     comments = null;                                    # Post comments on the watched merge requests (and issues)
#     issues = null;                                      # Post issues opened, closed and reopened
#     mergeRequests = null;                               # Post merge requests opened, marked ready, merged, closed and reopened
#     name = null;                                        # Name its Matrix user shows, instead of the project's last path part
#     pipelines = null;                                   # Post when a pipeline of an open merge request passes, fails or is canceled
#     project = …;                                        # The project, as group/project (or group/sub/project) or a link to it
# services.synapse.bridges.github.gitlab.token = "";      # GitLab token, or ""
# services.synapse.bridges.github.gitlab.userPrefix = "gitlab_";  # Start of every GitLab project's Matrix user name
# services.synapse.bridges.github.initialItems = 1;       # How many existing items to post for a newly switched-on item
# services.synapse.bridges.github.intervalSeconds = 900;  # How often each switched-on item is checked, in seconds
# services.synapse.bridges.github.issueCommentOwners = [ ];  # GitHub accounts whose watched repositories also post issue comments
# services.synapse.bridges.github.links = [ ];            # Old format: one GitHub page link per thing watched
#   each entry has:
#     url = …;                                            # Address of the GitHub page to watch
# services.synapse.bridges.github.login = "github";       # Matrix user name of the bot that makes the room
# services.synapse.bridges.github.owners = [ ];           # Matrix users invited to the room, as admins
# services.synapse.bridges.github.password = "";          # Seed of the appservice's two tokens: a long random text
# services.synapse.bridges.github.repos = [ ];            # GitHub repositories to watch, each posting as its own Matrix user
#   each entry has:
#     comments = null;                                    # Post new comments on issues and pull requests
#     commits = null;                                     # Post new commits: true for the default branch, or a branch name
#     issues = null;                                      # Post new issues (and their closes and reopens)
#     merges = null;                                      # Post new merged pull requests only (pulls already includes them)
#     name = null;                                        # Name its Matrix user shows, instead of the repository name
#     pulls = null;                                       # Post new pull requests (and their merges and closes)
#     releases = null;                                    # Post new releases
#     repo = …;                                           # The repository, as owner/repo or https://github.com/owner/repo
#     reviews = null;                                     # Post new comments on the code of pull requests
#     stars = null;                                       # Post new stars: who gave one, or round numbers on a popular repository
#     tags = null;                                        # Post new tags
# services.synapse.bridges.github.room = "GitHub";        # Name of the one room every repository posts in
# services.synapse.bridges.github.token = "";             # GitHub token for its API, or ""
# services.synapse.bridges.github.userAgent = "matrix-github-bridge";  # User-Agent sent to GitHub
# services.synapse.bridges.github.userPrefix = "github_";  # Start of every repository user's name
#
# ---- modules/server/synapse/gmessages.nix ------------------------------
# The mautrix-gmessages bridge: SMS/RCS from Google Messages
# services.synapse.bridges.gmessages.image = "dock.mau.dev/mautrix/gmessages:v26.08";  # Container image, from mautrix's own registry (dock.mau.dev)
#
# ---- modules/server/synapse/karakeep-links.nix -------------------------
# Matrix links and files saved to Karakeep, tagged by room
# services.synapse.karakeepLinks.apiKey = config.services.karakeep.apiKey;  # Karakeep API key: Karakeep's own (services.karakeep.apiKey) by default
# services.synapse.karakeepLinks.batchSize = 200;         # Events to read per query
# services.synapse.karakeepLinks.fileInto = "tag";        # Where a room's links go: a tag, a list, or both
# services.synapse.karakeepLinks.httpTimeout = 60;        # Seconds to allow each Karakeep request
# services.synapse.karakeepLinks.intervalSeconds = 60;    # How long to wait once caught up
# services.synapse.karakeepLinks.karakeepUrl = "http://127.0.0.1:${karakeep.port}";  # Base URL of the Karakeep instance to file into
# services.synapse.karakeepLinks.listPrefix = "room: ";   # Put before the room's name to make its list name
# services.synapse.karakeepLinks.migrateLists = false;    # Tag the bookmarks in the old per-room lists, once
# services.synapse.karakeepLinks.nextcloudUrl = null;     # Save private Nextcloud links to room attachments
# services.synapse.karakeepLinks.rooms = [ ];             # Rooms to collect from; empty means every room
# services.synapse.karakeepLinks.tagPrefix = "room: ";    # Put before the room's name to make its tag
#
# ---- modules/server/synapse/linkedin.nix -------------------------------
# The mautrix-linkedin bridge: LinkedIn messages as Matrix rooms
# services.synapse.bridges.linkedin.image = "dock.mau.dev/mautrix/linkedin:v26.09";  # Container image, from mautrix's own registry (dock.mau.dev)
#
# ---- modules/server/synapse/logs.nix -----------------------------------
# A small web endpoint that posts log lines into Matrix rooms
# services.synapse.bridges.logs.bind = "0.0.0.0";         # Address to listen on
# services.synapse.bridges.logs.login = "logbot";         # Matrix user name the service posts as
# services.synapse.bridges.logs.maxBodyBytes = 1048576;   # Largest request accepted, in bytes
# services.synapse.bridges.logs.maxMessageChars = 16000;  # Longest log line, in characters
# services.synapse.bridges.logs.msgtype = "m.notice";     # Matrix message type for log lines
# services.synapse.bridges.logs.openFirewall = true;      # Open port in the firewall
# services.synapse.bridges.logs.owners = [ the admin user ];  # Matrix users invited to each log room, as admins
# services.synapse.bridges.logs.password = "";            # Password of the service's Matrix user (login), made with it on first start
# services.synapse.bridges.logs.port = 8010;              # Port the HTTP endpoint listens on
# services.synapse.bridges.logs.roomPrefix = "Log: ";     # Text in front of every room name
# services.synapse.bridges.logs.token = "";               # Bearer token a program sends with each log line
#
# ---- modules/server/synapse/mail-fetch.nix -----------------------------
# Pulls mail from IMAP accounts into Postmoogle
# services.synapse.bridges.postmoogle.fetch.accounts = { };  # Mail accounts this host pulls, each under a short name
#   each named entry has:
#     address = …;                                        # The account's full email address
#     domain = <the domain part of `address`>;            # Domain part of the Postmoogle address
#     folders = [ "INBOX" ];                              # IMAP folders to pull from this account
#     imap = …;                                           # Where to pull this account's mail from
#       imap.host = …;                                    # Server to connect to
#       imap.password = …;                                # Password for this server
#       imap.port = 993;                                  # Port to connect to
#       imap.ssl = true;                                  # Encrypt the connection
#       imap.username = <the account's address>;          # Login name
#     mailbox = <the local part of `address`>;            # Postmoogle mailbox that gets this account's mail
#     smtp = null;                                        # Outgoing mail server for replies from this account's room
#       smtp.host = …;                                    # Server to connect to
#       smtp.password = …;                                # Password for this server
#       smtp.port = 587;                                  # Port to connect to
#       smtp.starttls = true;                             # Encrypt the connection
#       smtp.username = <the account's address>;          # Login name
# services.synapse.bridges.postmoogle.fetch.archive = null;  # Folder that keeps every fetched message as a real mail file
# services.synapse.bridges.postmoogle.fetch.cleanup.dryRun = false;  # Only log what would be moved; move nothing
# services.synapse.bridges.postmoogle.fetch.cleanup.enable = false;  # Turn on moving junk mail to Trash each night (needs archive)
# services.synapse.bridges.postmoogle.fetch.cleanup.onCalendar = "*-*-* 03:30:00";  # When the nightly run starts, as a systemd calendar time
# services.synapse.bridges.postmoogle.fetch.cleanup.rules = [ ];  # What counts as junk, first match wins
#   each entry has:
#     accounts = [ ];                                     # Account names it applies to (as in accounts)
#     enable = true;                                      # false keeps the rule written down but unused
#     from = null;                                        # Regular expression for the sender, any case
#     keepDays = …;                                       # Days a matching mail stays in the mailbox before it goes to Trash
#     name = …;                                           # What the rule is for, as it shows in the log
#     subject = null;                                     # Regular expression for the subject, any case
# services.synapse.bridges.postmoogle.fetch.delayMs = 250;  # Pause between messages, in milliseconds
# services.synapse.bridges.postmoogle.fetch.idle = true;  # Wait for new mail instead of polling for it
# services.synapse.bridges.postmoogle.fetch.interval = "5min";  # How often to poll, as a systemd time span
# services.synapse.bridges.postmoogle.fetch.maxMessageBytes = 26214400;  # Skip messages larger than this many bytes
# services.synapse.bridges.postmoogle.fetch.maxPerRun = 200;  # Messages delivered per account per run
# services.synapse.bridges.postmoogle.fetch.refresh = null;  # Pause after each poll ends, as a systemd time span
#
# ---- modules/server/synapse/matrix.nix ---------------------------------
# Every log of every machine (`matrix log`) in one Matrix room
# services.synapse.bridges.matrix.backlog = 200;          # Records of each kind read again whenever matrix log starts
# services.synapse.bridges.matrix.busyAfter = 3;          # Records of one log within digestMinutes that make it busy
# services.synapse.bridges.matrix.catchUpHours = 24;      # Hours back a record may be and still be posted
# services.synapse.bridges.matrix.digestLines = 5;        # How many of a busy log's newest records a digest shows
# services.synapse.bridges.matrix.digestMinutes = 10;     # Minutes a busy log's records wait, to come together in one message
# services.synapse.bridges.matrix.digestStatuses = [ "fail" ];  # Statuses of a busy log's records that the digest shows
# services.synapse.bridges.matrix.displayName = "Matrix";  # Name the bridge's user shows in the room
# services.synapse.bridges.matrix.exclude = [ "chat" ];   # Kinds of matrix log not to post
# services.synapse.bridges.matrix.fileSummaryMinutes = 60;  # Minutes between the summaries of file changes; 0 sends them one by one
# services.synapse.bridges.matrix.login = "matrix";       # Matrix user name the bridge logs in as
# services.synapse.bridges.matrix.loginBurstSeconds = 60;  # Seconds in which successful SSH logins from one address are one visit
# services.synapse.bridges.matrix.matrixPackage = …;      # The matrix command whose logs it follows
# services.synapse.bridges.matrix.newDeviceHosts = [ ];   # Machines whose network scans and new devices appear in the room
# services.synapse.bridges.matrix.notifyLogins = false;   # Post successful SSH logins with a mention
# services.synapse.bridges.matrix.owners = [ the admin user ];  # Matrix users invited to the room, as admins, and notified
# services.synapse.bridges.matrix.password = "";          # Password of the bridge's Matrix user (login): a long random text
# services.synapse.bridges.matrix.postErrors = false;     # Post every failure and warning, not just the important ones
# services.synapse.bridges.matrix.postFileChanges = false;  # Post file changes (fct's commands and fct-watch's changes)
# services.synapse.bridges.matrix.quietLimit = 6;         # Quiet messages sent one by one within digestMinutes, at most
# services.synapse.bridges.matrix.refreshMinutes = 60;    # Minutes after which matrix log is started again anyway
# services.synapse.bridges.matrix.repeatHours = 6;        # Hours the same important news stays quiet after it notified
# services.synapse.bridges.matrix.roomName = "Matrix";    # Name of the room the logs are posted in
# services.synapse.bridges.matrix.rules = [ security and device trouble, see the module ];  # Which records are important or urgent; the first rule that takes a record…
#   each entry has:
#     match = { };                                        # Record fields the rule needs, as matrix log --json prints them
#     notify = true;                                      # Whether the records this rule takes are important
#     pattern = null;                                     # A regular expression the record's text must contain
#     urgent = false;                                     # Notify each record at once, every time
# services.synapse.bridges.matrix.skip = [ rsync pairs, Syncthing, git-sync, vdirsyncer, ssh-link ];  # Records not to post at all, whatever the rules say
#   each entry has:
#     match = { };                                        # Record fields the rule needs, as matrix log --json prints them
#     pattern = null;                                     # A regular expression the record's text must contain
# services.synapse.bridges.matrix.storageCriticalPercent = 90;  # Disk usage percentage that triggers a critical alert in the Matrix room
# services.synapse.bridges.matrix.storageWarnPercent = 80;  # Disk usage percentage that triggers a warning in the Matrix room
# services.synapse.bridges.matrix.urgentCatchUpHours = 168;  # Hours back an urgent record may be and still be posted
#
# ---- modules/server/synapse/message-log.nix ----------------------------
# Writes every chat message Synapse stores to a JSON log
# services.synapse.logBatchSize = 500;                    # Events read per pass
# services.synapse.logBodies = true;                      # Include the message text
# services.synapse.logDatabasePort = 5433;                # Host port for Synapse's Postgres, on 127.0.0.1 only
# services.synapse.logIntervalSeconds = 30;               # Seconds between passes over the events table
# services.synapse.logMediaPath = null;                   # Folder to copy attachments into
# services.synapse.logPath = …;                           # JSON-lines file the messages are added to: alongside the other matrix…
# services.synapse.logSourcePatterns = <the localparts each bridge posts under>;  # Regular expression per source, matched against user IDs
# services.synapse.logSources = [ ];                      # Which conversations to log, by the bridge that owns them
#
# ---- modules/server/synapse/postmoogle.nix -----------------------------
# The Postmoogle email bridge: mail in and out of Matrix rooms
# services.synapse.bridges.postmoogle.dataSecret = …;     # Key Postmoogle encrypts the account data it keeps in Matrix with
# services.synapse.bridges.postmoogle.domains = [ ];      # Email domains to accept mail for
# services.synapse.bridges.postmoogle.image = "ghcr.io/etkecc/postmoogle@sha256:6b6fa02c230f360d752ba315bf997ee04aded2e90bee7821c9ff1e281042c71f";  # Container image
# services.synapse.bridges.postmoogle.listen = true;      # Open Postmoogle's SMTP ports on the host
# services.synapse.bridges.postmoogle.login = "postmoogle";  # Matrix user name the bridge logs in as
# services.synapse.bridges.postmoogle.openFirewall = true;  # Open the SMTP ports in the firewall
# services.synapse.bridges.postmoogle.owner = "@<admin>:<serverName>";  # Matrix user who owns the mailbox rooms the bot makes
# services.synapse.bridges.postmoogle.package = <the image's version with postmoogle-replies.patch>;  # Postmoogle program to run instead of the one in image
# services.synapse.bridges.postmoogle.password = …;       # Password of the bridge's Matrix user (login)
# services.synapse.bridges.postmoogle.relay = false;      # Send mail through the relay in relayHost, relayPort, relayUsername and…
# services.synapse.bridges.postmoogle.relayFrom = null;   # A mail account's smtp block to send all mail through
# services.synapse.bridges.postmoogle.relayHost = "";     # Server of the relay (relay), or ""
# services.synapse.bridges.postmoogle.relayPassword = …;  # Password at the relay
# services.synapse.bridges.postmoogle.relayPort = …;      # Port of the relay, as text
# services.synapse.bridges.postmoogle.relayUsername = …;  # Login name at the relay
# services.synapse.bridges.postmoogle.setupRooms = true;  # Let the bot make a room for each fetched mailbox that has none
# services.synapse.bridges.postmoogle.smtpPort = 25;      # Host port for incoming mail (SMTP)
# services.synapse.bridges.postmoogle.submissionPort = 587;  # Host port for SMTP submission over TLS
#
# ---- modules/server/synapse/room-analyzer.nix --------------------------
# Runs each message in chosen rooms through that room's prompt
# services.synapse.roomAnalyzer.apiKey = config.services.cliproxyapi.apiKey;  # Bearer token for endpoint
# services.synapse.roomAnalyzer.endpoint = "http://127.0.0.1:${cliproxyapi port}/v1/chat/completions";  # Full URL of the OpenAI-style chat API to ask
# services.synapse.roomAnalyzer.httpTimeout = 120;        # Seconds to wait for a model to answer
# services.synapse.roomAnalyzer.login = "ollama";         # Matrix user name the bot posts as
# services.synapse.roomAnalyzer.model = "claude-haiku-5-5";  # Model to ask, for rooms that do not name their own
# services.synapse.roomAnalyzer.password = "";            # Password of the bot's Matrix user (login)
# services.synapse.roomAnalyzer.rooms = [ ];              # Rooms to act on, and what to do in each
#   each entry has:
#     apiKey = null;                                      # Bearer token for this room's endpoint
#     contains = false;                                   # Match every room whose name contains match
#     enable = true;                                      # Use this rule
#     endpoint = null;                                    # Where to ask, for this room only
#     match = …;                                          # The room: its exact name, alias or room ID
#     model = null;                                       # Model for this room; null uses the top-level model
#     prefix = false;                                     # Match every room whose name starts with match
#     prompt = …;                                         # The system prompt for this room
#     replaceOriginal = false;                            # Post the original and the answer as one message
#     skipWhen = "NONE";                                  # An answer equal to this, or empty, posts nothing
# services.synapse.roomAnalyzer.separator = "────────────────────";  # Line between the original message and the answer
#
# ---- modules/server/synapse/rss.nix ------------------------------------
# The RSS bridge: RSS and Atom feeds as Matrix rooms, one per feed
# services.synapse.bridges.rss.feeds = { };               # Feeds to post, as name = URL
# services.synapse.bridges.rss.fetchTimeout = 30;         # Seconds to wait for one feed
# services.synapse.bridges.rss.initialItems = 3;          # How many existing items to post when a feed is first seen
# services.synapse.bridges.rss.intervalSeconds = 900;     # Seconds between passes over every feed
# services.synapse.bridges.rss.login = "rssbot";          # Matrix user name the bridge logs in as
# services.synapse.bridges.rss.maxImageBytes = 5242880;   # Largest image to attach to an item, in bytes
# services.synapse.bridges.rss.owners = [ the admin user ];  # Matrix users invited to each feed room, as admins
# services.synapse.bridges.rss.password = "";             # Password of the bridge's Matrix user (login)
# services.synapse.bridges.rss.summaryChars = 400;        # How much of each item's text to post, in characters
# services.synapse.bridges.rss.userAgent = "matrix-rss-bridge";  # User-Agent to send
#
# ---- modules/server/synapse/signal.nix ---------------------------------
# The mautrix-signal bridge: Signal chats as Matrix rooms
# services.synapse.bridges.signal.image = "dock.mau.dev/mautrix/signal:v26.12";  # Container image, from mautrix's own registry (dock.mau.dev)
# services.synapse.bridges.signal.watchdog = true;        # Restart the bridge when it keeps failing to reach Signal
#
# ---- modules/server/synapse/sms.nix ------------------------------------
# The SMS bridge: the texts of every phone Nixup configures, as Matrix rooms (appservice)
# services.synapse.bridges.sms.appservice = { };          # The appservice the SMS users belong to (the KDE Connect bridge's): id,…
# services.synapse.bridges.sms.deviceOwners = { };        # Whose each phone is, by its name (its networking.hostName)
# services.synapse.bridges.sms.jobTimeoutSeconds = 600;   # How long a text written in Matrix waits for its phone, in seconds
# services.synapse.bridges.sms.observers = [ ];           # More Matrix users invited to every room the bridge makes
# services.synapse.bridges.sms.port = 8090;               # Port the bridge listens on, for Synapse and for the phones
# services.synapse.bridges.sms.userPrefix = "sms_";       # Name prefix for the per-number users and the bridge's bot
#
# ---- modules/server/synapse/whatsapp.nix -------------------------------
# The mautrix-whatsapp bridge: WhatsApp chats as Matrix rooms
# services.synapse.bridges.whatsapp.image = "dock.mau.dev/mautrix/whatsapp:v26.08";  # Container image, from mautrix's own registry (dock.mau.dev)
#
# ---- modules/server/t3code ---------------------------------------------
# T3 Code, the control plane for coding agents, in an OpenShell sandbox on this machine
# services.t3code.address = …;                            # This machine's Tailscale address, where T3 Code answers on the tailnet
# services.t3code.cpu = "4";                              # CPUs the sandbox may use (OpenShell's --cpu: 2, 500m, …)
# services.t3code.dataPath = "/sandbox/data";             # Where the volume is inside the sandbox (T3CODE_HOME is its t3/ folder)
# services.t3code.memory = "8Gi";                         # Memory the sandbox may use (OpenShell's --memory: 4Gi, 512Mi, …)
# services.t3code.packages = with pkgs; [ openssh gh nodejs python3 gnumake ];  # Programs in T3 Code's image besides openshell.sandboxPackages
# services.t3code.port = 3773;                            # Port T3 Code answers on, on this machine's tailnet address
# services.t3code.sandboxName = "t3";                     # Name of the OpenShell sandbox T3 Code runs in (openshell sandbox connect…
# services.t3code.skillPool = null;                       # Folder of public skills to offer in pm shell skill
# services.t3code.skillSettings = { };                    # Project shell defaults for each selected skill by name
#   each named entry has:
#     adb = false;                                        # Turn on the host ADB connection when online
#     builds = false;                                     # Turn on device and system builds through pmc
#     environment = { };                                  # Non-secret defaults for pm shell env
#     packages = [ ];                                     # Package names accepted by pm shell package add
#     paths = [ ];                                        # Host shares to mount when present
#       paths.mode = "r";                                 # Access to existing host files and directories
#       paths.source = …;                                 # Host path, absolute or starting with ~/ for the shell owner
#       paths.target = …;                                 # Mount location under /sandbox
# services.t3code.volume = "matrix-t3code";               # Docker volume with T3 Code's state, the projects and Claude Code's and…
#
# ---- modules/server/taiga ----------------------------------------------
# A web app for planning projects: backlogs, sprints, boards
# services.taiga.admin.email = …;                         # Address of the superuser
# services.taiga.admin.password = …;                      # Password of the superuser
# services.taiga.admin.username = …;                      # User name of Taiga's superuser
# services.taiga.dataPath = "/var/lib/taiga";             # Folder where Taiga keeps its data
# services.taiga.database.name = …;                       # Name of Taiga's Postgres database
# services.taiga.database.password = …;                   # Password of that database user
# services.taiga.database.user = …;                       # User Taiga logs in to its Postgres database as
# services.taiga.openFirewall = true;                     # Open port in the firewall
# services.taiga.port = 8009;                             # Host port Taiga's frontend is published on
# services.taiga.secretKey = …;                           # Django's secret key for Taiga's back end (SECRET_KEY): it signs logins and…
# services.taiga.user = …;                                # The user Taiga's folders belong to, who may also use docker without sudo:…
#
# ---- modules/server/vaultwarden ----------------------------------------
# A password server for the Bitwarden apps, over HTTPS, in one of two ways:
# services.vaultwarden.adminToken = "";                   # The admin page's token as an Argon2 hash ($argon2id$…), never the token…
# services.vaultwarden.bitwardenSync.credentialsFile = "<user's home>/.config/matrix/vaultwarden-bitwarden.json";  # The two accounts' logins, as JSON, readable by its owner only. { "source":…
# services.vaultwarden.bitwardenSync.enable = true;       # Keep a copy of the vault in a bitwarden.com account
# services.vaultwarden.bitwardenSync.interval = "*:0/15";  # How often to look for changes, as a systemd calendar time
# services.vaultwarden.bitwardenSync.user = …;            # The main user, whose home holds credentialsFile
# services.vaultwarden.dnsName = …;                       # This machine's MagicDNS name, its address on the tailnet (tailscaleServe)
# services.vaultwarden.importFrom = null;                 # A folder with another server's vault, moved in at the first start
# services.vaultwarden.openFirewall = true;               # Open ports 80 and 443 in the firewall, on a domain
# services.vaultwarden.publicDomain = null;               # Its domain on the open internet, whose DNS points at this machine
# services.vaultwarden.tailnetProxyPort = 8223;           # Port of the small nginx between tailscale serve and Vaultwarden, on the…
# services.vaultwarden.tailscalePath = "/vault";          # The path of the address on the tailnet, like "/vault"
# services.vaultwarden.tailscaleServe = false;            # Serve it on the tailnet only, at https://<this…
# services.vaultwarden.tailscaleServePort = 443;          # HTTPS port on the tailnet: 443, 8443 or 10000
#
# ---- modules/server/wazuh ----------------------------------------------
# A security monitor (SIEM) for the logs of your machines
# services.wazuh.dataPath = "/var/lib/wazuh";             # Folder where Wazuh keeps its data
# services.wazuh.openFirewall = true;                     # Open port and the agent/API ports in the firewall
# services.wazuh.port = 8008;                             # Host port the Wazuh dashboard is published on
# services.wazuh.user = …;                                # The user Wazuh's folders belong to, who may also use docker without sudo:…
#
# ==== END GENERATED OPTION LIST ====
