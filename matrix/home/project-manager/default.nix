# project-manager — `pm` (projects, branches, git shortcuts) and `pmc`
# (build, run, sign and publish: Android apps, the usual build systems, and
# what a project's own scripts do).
#
# How it works:
#   1. `pm clone <url|name>` makes ~/Projects/<Name>/ with branches/main
#      (cloned, or a new git repo), scripts/, secrets/, … and project.json,
#      then opens its tmux session in a new terminal. `pm new <name>` first
#      makes the GitHub repo with gh.
#   2. `pm branch <name>`, run inside that tmux session, adds the branch in
#      every branches* folder of the project and pushes it.
#   3. Short git commands (`pm c`, `pm p`, `pm pl`, …) are listed by `pm -h`.
#   4. `pmc` builds, runs, signs and publishes the project you are in: an
#      Android app, or what CMake, cargo, npm, … make (`pmc <kind> build`).
#      Files go to its builds/, keys come from its secrets/, and a script of
#      its own (scripts/build-apk-release, run-apk-debug, …) does a step in
#      place of pmc. By default missing values stop the command. --ask
#      enables questions. pmc test sends the next signed test to testers.
#      pmc repo manage lists both shared repositories from any folder.
#      pmc publish and republish use a versioned file in builds/ and only
#      the selected stores. `pmc publish --status` reads their progress.
#      `pmc build -m` builds the branch on another of your machines
#      (the Matrix's machines, not a phone): its main branch folder there, switched
#      to the branch, into its builds/.
#      Host build clients and their Java and Gradle tools share pmc.slice.
#      Its soft RAM threshold is pmc.buildMemory. The system Nix daemon
#      has separate limits. Use pmc limited to run other commands in the slice.
#      Installed where Android work happens: see `pmc.enable`.
#
# Use it:      import it in a host's home-manager.users.<user>: imports = [ …/matrix/home/project-manager ];
{ config, pkgs, lib, osConfig ? { }, ... }:

let
  printer = import ../../helpers/printer-helper.nix { inherit pkgs lib; };
  cfg = config.services.project-manager;
  # The same commands in the project image, with sandbox paths and no
  # host inventory. Only the host launcher can create another sandbox.
  sandboxConfig = cfg // {
    projectsRoot = "/sandbox/Projects";
    pmc = cfg.pmc // {
      enable = true;
      fdroidRepo = "/sandbox/Opt/fdroid-repo";
      fdroidTestRepo = "/sandbox/Opt/fdroid-test-repo";
    };
  };

  pmApp = sandbox: let
    cfg = if sandbox then sandboxConfig else config.services.project-manager;
    projectHosts = if sandbox then [ ] else osConfig.services.t3code.projectHosts or [ ];
    projectShell = projectHosts != [ ];
    # A local sandbox must never shadow an existing project action.
    projectActions = [ "list" "open" "claude" "resume" "codex" "t3" "pair" "add" "stop"
      "config" "package" "skill" "path" "env" "catalog" "live" "health" "connect" "pair-running" ];
    names = if sandbox then [ ] else map (shell: shell.name) (osConfig.services.openshell.shells or [ ]);
    localShells = lib.subtractLists (lib.optionals projectShell projectActions) names;
    configShell = projectShell && lib.elem "config" names;
  in printer.mkApp {
    name = "pm";
    description = "project + git shortcuts";
    usage = if sandbox then "pm <command> [args]" else "pm --pick | pm <command> [args]";

    help = [
      {
        section = "Project";
        items = lib.optional (!sandbox)
          { action = "--pick"; desc = "Choose a project with fzf on this machine or a configured project host. Open or rejoin its tmux session"; }
        ++ [
          { action = "clone [--depth <n>] <url|name>"; desc = "A project folder from a git URL (cloned) or a name (git init), and its tmux session — pm clone -h"; }
          { action = "new <name>"; desc = "Create a private GitHub repo with gh, then pm clone it"; }
          { action = "branch <branch-name>"; desc = "Branch off this tmux session's project in every branches* group, push it, rename the window"; }
          { action = "new branch <name>"; desc = "Run pm branch in a new tmux window for this project"; }
        ] ++ lib.optional (localShells != [ ])
          { action = "shell <name> [command ...]"; desc = "Open a local OpenShell sandbox or run a command in it. Choose one with matrix shell --pick"; }
        ++ lib.optionals projectShell [
          { action = "shell"; desc = "Open this folder in the project's OpenShell sandbox and connect T3 at the project root. Codex and Claude default to max effort"; }
          { action = "shell --branch claude|resume"; desc = "Open the agent used by the branch panes" + lib.optionalString configShell ". Matrix checkouts use matrix shell config"; }
          { action = "shell config [--project <name>]"; desc = "Show network, builds, packages, skills, variables and access"; }
          { action = "shell config network on|off|reset"; desc = "Off keeps Claude and Codex model access and blocks the web, GitHub, GitLab and Android devices"; }
          { action = "shell config adb on|off|reset"; desc = "Control access to authorized Android devices when online. Reset follows the selected skills"; }
          { action = "shell config builds on|off|reset"; desc = "Control device and system builds in pmc. Reset follows the selected skills. Local checks always work"; }
          { action = "shell package add|remove|reset <name>…"; desc = "Change project packages, including defaults, on the selected machine"; }
          { action = "shell package list [--project <name>]"; desc = "Show required, default, skill, added and removed packages"; }
          { action = "shell skill [--project <name>]"; desc = "Choose shared skills and their tools, variables and paths. Android includes builds and ADB. Stop and reopen to apply"; }
          { action = "shell skill list|reset"; desc = "Show available and selected skills or clear the saved selection"; }
          { action = "shell path add a+r[wx] <source> [target]"; desc = "Share a file or folder with project shells. Use a-w to drop write access"; }
          { action = "shell path list|remove|reset [source]"; desc = "Show, remove or restore host shares, including the project itself"; }
          { action = "shell env set NAME=VALUE…"; desc = "Set non-secret project variables. Use env add NAME to copy a host value"; }
          { action = "shell env list|remove|reset [name]"; desc = "Show, remove or restore project variables"; }
          { action = "shell list [--host <machine>]"; desc = "List one shell per project on the selected machine"; }
          { action = "shell add [--pick]"; desc = "Add a project to the shared T3 page in your browser"; }
          { action = "shell [open|claude|t3|pair|stop] [--pick]"; desc = "Use this project or pick a machine and project. Pair prints a one-time link"; }
          { action = "shell codex [--pick]"; desc = "Start Codex. Paste an image with Ctrl+V on Wayland or from a configured SSH desktop. Use Alt+V inside pm shell"; }
          { action = "shell codex resume --last"; desc = "Continue the latest Codex conversation in this folder"; }
          { action = "shell <action> --host <machine> [<folder>]"; desc = "Run there using a relative path such as MatrixProject/branches/debug"; }
        ] ++ [
          { action = "<name> <shortcut> [<branch>]"; desc = "Run a git shortcut across every branch folder of a project (every branches* group)"; }
        ];
      }
      {
        section = "Commit";
        items = [
          { action = "c"; desc = "Commit the entries in Commit.md. The first entry can finish a resolved merge. See pm c -h"; }
          { action = "c --hunks <file>..."; desc = "Show numbered changes to split a file between commits"; }
          { action = "c --dry-run"; desc = "Check the draft and show which changes each commit will include"; }
          { action = "c \"<message>\""; desc = "Commit all changes with your message, leaving drafts alone"; }
        ];
      }
      {
        section = "Commit helpers";
        items = [
          { action = "l"; desc = "Log, graph and relative dates"; }
          { action = "d [<c1> [<c2>]]"; desc = "Diff the working tree, or between two commits"; }
          { action = "undo"; desc = "Undo the last commit, keeping changes staged"; }
          { action = "ab"; desc = "Abort an in-progress rebase or merge, recursively"; }
          { action = "stash"; desc = "Stash changes"; }
          { action = "unstash"; desc = "Pop stashed changes"; }
        ];
      }
      {
        section = "Send";
        items = [
          { action = "p [<branch>]"; desc = "Push"; }
          { action = "pf [<branch>]"; desc = "Push --force-with-lease"; }
        ];
      }
      {
        section = "Get";
        items = [
          { action = "pl [<branch>]"; desc = "Pull"; }
          { action = "pr [<branch>]"; desc = "Rebase the current branch onto <branch>, fetched fresh from origin"; }
          { action = "pm [<branch>]"; desc = "Fetch from origin, merge into the current branch and show how many commits came in. Ignores pull.rebase"; }
          { action = "fm [<branch>]"; desc = "Fetch and merge from the upstream remote (fork sync)"; }
          { action = "fr [<branch>]"; desc = "Fetch and rebase onto the upstream remote (fork sync)"; }
        ];
      }
      {
        section = "Branches";
        items = [
          { action = "b <branch>"; desc = "Create and check out a new branch"; }
          { action = "bd <branch>"; desc = "Delete a local branch"; }
          { action = "brd <branch>"; desc = "Delete a branch on origin"; }
          { action = "bren [<old>] <new>"; desc = "Rename a local branch; old defaults to current"; }
          { action = "brren [<old>] <new>"; desc = "Rename a branch on origin; old defaults to current"; }
        ];
      }
      {
        section = "Composite";
        items = [
          { action = "sent [\"<message>\"] <branch>"; desc = "pm c, sync onto <branch> (rebase, merge on conflict), then pm pf"; }
          { action = "get <branch>"; desc = "pm pl, sync onto <branch>, then pm pf"; }
          { action = "get-all"; desc = "pm pl once, then sync and pm pf against every branch on origin"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--no-sub"; desc = "Do not cascade into immediate subdirectories that are their own repos"; }
          { action = "--verbose"; desc = "Classic uncolored git output everywhere, instead of one line per step"; }
          { action = "-h, --help"; desc = "Show this help, or a command's: pm clone -h"; }
        ];
      }
      {
        section = "Notes";
        items = [
          { action = "pm create"; desc = "The old name of pm clone; still works"; }
        ] ++ lib.optional cfg.pmc.enable
          { action = "pmc"; desc = "Build, run, sign and publish these projects (Android apps, CMake, cargo, npm, …) — pmc -h"; };
      }
    ];

    topics = [
      {
        name = "c";
        description = "Commit the entries in Commit.md in order, or supply a single message.";
        usage = "pm c [--dry-run | --hunks <file>... | \"<message>\"]";
        help = [
          {
            section = "Commit.md at the repository root";
            items = [
              { action = "[FIX] Repair login"; desc = "With no issue, start with [FIX] or [FEATURE] and a title"; }
              { action = "#42 [FIX] Repair login"; desc = "If the user named an issue, put its number first"; }
              { action = "- Explain the change"; desc = "Optional message lines go under the title"; }
              { action = "Files:"; desc = "List the files for this entry. A lone entry can omit this list to include all changes"; }
              { action = "- src/login.py"; desc = "Include a whole file by its path from the repository root"; }
              { action = "- src/shared.py @1,3"; desc = "Include changes 1 and 3 only. Another entry can take @2"; }
              { action = "#43 [FEATURE] Add logout"; desc = "Start the next entry and give it its own Files: list"; }
            ];
          }
          {
            section = "During a merge";
            items = [
              { action = "First entry"; desc = "List all resolved text conflicts here. Git's automatic merge changes are included. Later entries stay separate"; }
              { action = "pm c --dry-run"; desc = "Review the full merge and check for conflict markers without staging or committing"; }
              { action = "pm c"; desc = "Finish the merge with the first message, then commit the remaining entries. Resolve and stage binary or deletion conflicts manually"; }
            ];
          }
          {
            section = "Commands";
            items = [
              { action = "pm c --hunks src/shared.py"; desc = "Show numbers for separate edits in a tracked text file"; }
              { action = "pm c --dry-run"; desc = "Check all entries and preview their files without changing anything"; }
              { action = "pm c"; desc = "Commit in order. A failure leaves unfinished entries in the draft for retry"; }
              { action = "pm c \"<message>\""; desc = "Commit all changes recursively with your own message and keep the draft"; }
            ];
          }
        ];
      }
      {
        name = "clone";
        description = "Make a project folder from a git URL, or a new one from a name.";
        usage = "pm clone [--depth <n>] <url|name>";
        help = [
          {
            section = "What it makes";
            items = [
              { action = "<projects>/<Name>"; desc = "The project folder; the name in CamelCase, so my-app and my_app become MyApp"; }
              { action = "branches/main"; desc = "The clone of <url>, or a new git repo for a name"; }
              { action = "the other folders"; desc = "Empty: assets, builds, referanced-repos, scripts, secrets, tests, tools"; }
              { action = "project.json"; desc = "Its name, repo URL, and when and on which machine it was made"; }
              { action = "tmux session <Name>"; desc = "An EDITOR window with nvim and a main window" + lib.optionalString projectShell " with Claude in OpenShell alongside a host shell"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "--depth <n>"; desc = "A shallow clone with only the last <n> commits"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "refuses"; desc = "When the folder, or a tmux session of that name, already exists"; }
              { action = "pm create"; desc = "The old name of this command; still works"; }
            ];
          }
        ];
        paths = [
          { name = "projects"; path = cfg.projectsRoot; desc = "Where every project folder is made"; }
        ];
      }
    ];

    runtimeInputs = [ pkgs.git pkgs.gnugrep pkgs.coreutils pkgs.tmux pkgs.gh pkgs.python3 ]
      ++ lib.optionals (!sandbox) [ pkgs.fzf pkgs.openssh ];

    preamble = ''
      PERSEPHONE_PROJECTS_ROOT="${cfg.projectsRoot}"
      PM_COMMIT_HELPER="${./pm_commit.py}"
      PM_PROJECT_SHELL=${if projectShell then "1" else "0"}
      PM_CONFIG_SHELL="${lib.optionalString configShell "${osConfig.services.openshell.package}/bin/matrix-shell"}"
      PM_IN_SANDBOX=${if sandbox then "1" else "0"}
    '' + lib.optionalString (!sandbox) ''
      # The remote picker passes the folder verbatim, even if it looks like a pm flag.
      if [[ ''${1:-} == --pick && ''${2:-} != -h && ''${2:-} != --help ]]; then
        exec python3 -I ${./pm_pick.py} "$PERSEPHONE_PROJECTS_ROOT" ${lib.escapeShellArg thisHost} \
          ${lib.escapeShellArg (builtins.toJSON projectHosts)} "''${@:2}"
      fi
    '' + lib.optionalString (localShells != [ ]) ''
      # Forward program flags before pm handles --help, --verbose or --no-sub.
      if [ "''${1:-}" = shell ]; then
        case "''${2:-}" in
          ${lib.concatStringsSep "|" (map lib.escapeShellArg localShells)})
            # Explicit actions also handle names like "status" or "start".
            if [ "$#" -eq 2 ]; then
              exec ${osConfig.services.openshell.package}/bin/matrix-shell open "$2"
            fi
            exec ${osConfig.services.openshell.package}/bin/matrix-shell exec "$2" -- "''${@:3}"
            ;;
        esac
      fi
    '';

    text = import ./pm-script.nix { };
  };

  # --- pmc ------------------------------------------------------------------

  # The F-Droid wizard: fdroid-submit.sh is a copy of fdroidPublisher in
  # ~/Projects/FdroidPublisher (and AgentsOfSmith), a 6,000-line interactive
  # program developed there. A rewrite would fork it, and it was never written
  # to pass shellcheck, so it is run by bash as it is rather than built through
  # mkApp. The copy carries three additions for pmc, which an update copied
  # over from there has to keep: --app <id> (no task list first), a new
  # version going into your merge request for the app that is still open
  # rather than a second one, that merge request renamed after it, and the
  # task list brought up to date first (refresh_tasks: a merge request that
  # was merged, a version F-Droid has published).
  #
  # Its tools are put AFTER yours on PATH, not before: it is built to use
  # what this machine has — your fdroid, flutter, gradle and python (cli-fdroid
  # and ide-android) — and these only stand in for what is missing. It finds
  # fdroidserver's checkout by itself (~/Opt/fdroidserver, a project's tools/,
  # or it offers to download one), and keeps its answers and tasks in
  # ~/.config/storepublisher, so nothing about it depends on where it lives.
  fdroidTools = with pkgs; [
    git
    glab
    gh
    curl
    jq
    python3
    openssh            # ssh, ssh-keygen, ssh-keyscan
    unzip
    file               # the scanner's stand-in for python-magic
    binutils-unwrapped # strings
    diffutils
    gnupatch
    coreutils
    findutils
    gnused
    gnugrep
    gawk
    openjdk            # keytool, java
  ];

  fdroidSubmit = sandbox: pkgs.runCommand "fdroid-submit" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    install -Dm644 ${./fdroid-submit.sh} $out/share/fdroid-submit/fdroid-submit.sh
    makeWrapper ${pkgs.bash}/bin/bash $out/bin/fdroid-submit \
      --add-flags $out/share/fdroid-submit/fdroid-submit.sh \
      --suffix PATH : ${lib.makeBinPath (fdroidTools ++ lib.optional (!sandbox) pkgs.fdroidserver)}
  '';

  # What pmc brings when this machine has none of its own, put after yours on
  # PATH: an adb that differs from the one Android Studio started kills its
  # server, and Gradle builds with whatever `java` comes first. apksigner
  # too, so a machine with no SDK yet can still check a release's key. The
  # other build tools (zipalign, aapt2) and flutter come from the SDK,
  # found the way Android Studio puts it (ANDROID_HOME).
  # Project shells get the Android commands from their selected packages.
  pmcFallbacks = sandbox: with pkgs; [ bubblewrap openjdk python3 ]
    ++ lib.optionals (!sandbox) [ android-tools apksigner bundletool ];

  storePython = pkgs.python3.withPackages (p: [ p.google-auth p.requests p.pyyaml ]);
  storePublishers = sandbox: pkgs.runCommand "pmc-stores" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    makeWrapper ${storePython}/bin/python3 $out/bin/pmc-github \
      --add-flags "-I ${./pmc_github.py}"
    makeWrapper ${storePython}/bin/python3 $out/bin/pmc-play \
      --add-flags "-I ${./pmc_play.py}"
    makeWrapper ${storePython}/bin/python3 $out/bin/pmc-fdroid \
      --add-flags "-I ${./pmc_fdroid.py}" ${lib.optionalString (!sandbox) "--suffix PATH : ${pkgs.fdroidserver}/bin"}
  '';

  # Where `pmc build -m` can send a build: every machine of the Matrix but
  # this one and the phones (matrix.machine.system = "android") that this one may reach and
  # that may reach it (matrix.machine.access in their host files): a build takes
  # the project's secrets/ (its signing keys) there, so never to a test
  # machine. The ones on the open internet are not among network-helper's
  # hosts, so no source or key goes there. One line each: name, user,
  # address, SSH port, description.
  thisHost = osConfig.networking.hostName or "";
  net = (import ../../helpers/network-helper.nix { }).forHost thisHost;
  buildMachines = lib.concatStrings (lib.mapAttrsToList
    (name: h: lib.optionalString (h.system != "android" && name != thisHost)
      "${name}\t${h.user}\t${h.ip}\t${toString h.sshPort}\t${h.description}\n")
    net.peers);

  pmcApp = sandbox: let
    cfg = if sandbox then sandboxConfig else config.services.project-manager;
    publishers = storePublishers sandbox;
  in printer.mkApp {
    name = "pmc";
    description = "Build, run, sign and publish the project you are in: an Android app, or what the usual build systems make.";
    usage = "pmc [<kind>] <action> [<variant>] [options]";

    help = [
      {
        section = "Actions";
        items = [
          { action = "run [debug] [<device>]"; desc = "Build and start the debug version. Android uses the selected phone or emulator"; }
          { action = "test"; desc = "Upload the matching signed APK or build the next test. Keep the latest two versions per app"; }
          { action = "repo manage"; desc = "List apps and versions in test and myrepo from any folder. Use pmc repo edit or remove to change them"; }
          { action = "publish <destination>..."; desc = "Build and send a release to github, fdroid, myrepo, playstore or all"; }
          { action = "publish --status"; desc = "Show remote releases, test builds, F-Droid requests and pipelines, and Play review states"; }
          { action = "republish <destination>..."; desc = "Correct an existing release with a higher Android code and the same notes. Skip Play"; }
          { action = "build <debug|release|test>"; desc = "Build locally into builds/ without publishing. The debug and release shortcuts also work"; }
          { action = "build-publish <test|release>"; desc = "Compatibility command including the project's additional publish scripts"; }
          { action = "sign [<apk|aab>...] [<key>]"; desc = "Sign existing APKs or bundles with the project's key"; }
          { action = "scripts [<name>]"; desc = "List project scripts or run the one named"; }
          { action = "fdroid --ask"; desc = "Open the manual F-Droid metadata wizard"; }
          { action = "limited <command>..."; desc = "Run another command through pmc, including local checks such as pmc limited ./gradlew test — pmc limited -h"; }
          { action = "forget"; desc = "Forget what pmc keeps for this project: the app, flavor, version, kind"; }
          { action = "version"; desc = "Which pmc this is"; }
        ];
      }
      {
        section = "Kinds";
        items = [
          { action = "(none named)"; desc = "Prefer an Android app. If ambiguous, supply a kind or use --ask to remember one"; }
          { action = "apk"; desc = "An Android app: Flutter, Gradle (React Native and Capacitor's android/), Mozilla trees built with mach"; }
          { action = "cmake, meson, make"; desc = "Built into build/<variant> (make: its release, debug or run target when it has one)"; }
          { action = "cargo, go, zig"; desc = "cargo build/run, go build/run, zig build/run; rust and golang name them too"; }
          { action = "node, deno, python"; desc = "package.json's build and dev/start scripts (npm, pnpm, yarn, bun), deno tasks, uv build and main.py"; }
          { action = "dotnet, maven, gradle"; desc = ".NET, Maven, and Gradle that is not Android"; }
          { action = "nix, just, c, cpp"; desc = "nix build/run, just build/run, and .c or .cpp files with no build system"; }
          { action = "a project's own"; desc = "Named by its scripts: build-xpi-release makes xpi a kind (pmc xpi build)"; }
        ];
      }
      {
        section = "Project scripts";
        items = [
          { action = "<action>-<kind>-<variant>"; desc = "In <project>/scripts (or the repository's scripts/): build-apk-release, run-apk-debug, build-ios-debug, publish-web-release"; }
          { action = "build-, run- scripts"; desc = "Run in place of pmc's own build or run of that kind and variant"; }
          { action = "publish- scripts"; desc = "publish-apk-release and publish-apk-test handle the configured repositories"; }
          { action = "test-<kind>-<what>"; desc = "The project's checks (test-apk-unit, test-xpi-e2e): pmc scripts runs them"; }
          { action = "no options"; desc = "Scripts use PMC_ANSWER_* settings. Add --ask to answer missing questions"; }
          { action = "how to write one"; desc = "${cfg.projectsRoot}/Common/docs/project-scripts.md, and the template in Common/templates"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "--ask"; desc = "Allow interactive questions. Without this, pmc stops and reports missing information"; }
          { action = "--version X.Y.Z"; desc = "Override the Git branch version for publish or republish"; }
          { action = "-o, --output <folder>"; desc = "Where built and signed files go (default: the project's builds/)"; }
          { action = "-k, --key <key>"; desc = "The signing key: a keystore, a key.properties, or a file name in secrets/"; }
          { action = "-m, --machine [<name>]"; desc = "Build into another machine's builds/ folder. Name it or use --ask to choose"; }
          { action = "--module <app>"; desc = "Which app of a build that has several (:fenix, app); kept for next time"; }
          { action = "--flavor <name>"; desc = "Which product flavor to build (fdroid, play), or all; kept for next time"; }
          { action = "--memory <size|none>"; desc = "On the host only, change the soft RAM threshold for pmc.slice during this run (12G, 75%, none)"; }
          { action = "-- <argument>..."; desc = "What the program pmc run starts is given (pmc cargo run -- --help)"; }
          { action = "-h, --help"; desc = "Show this help, or a command's: pmc build -h"; }
        ];
      }
      {
        section = "Project folders";
        items = [
          { action = "branches*/<branch>/…"; desc = "Run inside a branch folder (of any branches* group): that branch's project"; }
          { action = "elsewhere in a project"; desc = "Choose the branch with PMC_ANSWER_BRANCH or --ask when several exist"; }
          { action = "outside the projects"; desc = "The project in or above this folder, in its git repository; files go to ./builds"; }
          { action = "memory"; desc = "Build clients and Gradle and Kotlin daemons share a soft RAM threshold of ${cfg.pmc.buildMemory} in pmc.slice"; }
          { action = "what is missing"; desc = "Supply the reported input or rerun with --ask"; }
        ];
      }
    ];

    paths = [
      { name = "builds"; path = "${cfg.projectsRoot}/<name>/builds"; desc = "Every file pmc builds or signs"; }
      { name = "keys"; path = "${cfg.projectsRoot}/<name>/secrets"; desc = "key.properties, <app>.key, or any keystore; a new key is made here"; }
      { name = "scripts"; path = "${cfg.projectsRoot}/<name>/scripts"; desc = "The project's own scripts (pmc scripts lists them)"; }
      { name = "kept"; path = "~/.config/pmc/projects.json"; desc = "Per project: the app, flavor and kind picked, and a version given to Gradle (pmc forget)"; }
      { name = "sent builds"; path = "~/.cache/pmc/sent"; desc = "On a machine a build is sent to (pmc build -m): what the last one of each branch reported, and the version files it wrote"; }
      { name = "own repo"; path = cfg.pmc.fdroidRepo; desc = "Your F-Droid repository: apps/<app>.conf and .yml, published by the project script publish-apk-release that names PMC_FDROID_REPO ($PMC_FDROID_REPO names another)"; }
      { name = "test repo"; path = cfg.pmc.fdroidTestRepo; desc = "The test repository used by publish-apk-test. Set PMC_FDROID_TEST_REPO to choose another"; }
      { name = "f-droid"; path = "~/.config/storepublisher"; desc = "The F-Droid wizard's answers (your fdroiddata clone, fork and GitLab user), and one task per app"; }
    ];

    topics = [
      {
        name = "limited";
        description = "Run a command locally, sharing the host build memory group when available.";
        usage = "pmc limited [--memory <size|none>] <command> [<argument>...]";
        help = [
          {
            section = "Examples";
            items = [
              { action = "pmc limited nix flake check"; desc = "Check a flake in the project shell with builds off"; }
              { action = "pmc limited ./gradlew test"; desc = "Gradle tasks that are not a build: tests, lint, a one-off task"; }
              { action = "pmc limited java -jar x.jar"; desc = "Java, Kotlin, and any other build tool: cargo test, npm run build, make, ffmpeg"; }
              { action = "pmc limited python3 x.py"; desc = "A heavy script that does not load pmc"; }
            ];
          }
          {
            section = "How";
            items = [
              { action = "pmc.slice"; desc = "Host builds and project shells with builds on share this memory group, including their Gradle and Kotlin daemons"; }
              { action = "their share"; desc = "Above ${cfg.pmc.buildMemory} of RAM (services.project-manager.pmc.buildMemory), the kernel throttles the group and reclaims memory"; }
              { action = "swap"; desc = "The group defaults to 4 GiB of swap. The system Nix daemon has separate RAM, swap and CPU limits"; }
              { action = "daemons"; desc = "Host pmc also moves existing Gradle and Kotlin daemons into the group. Shell builds include the daemons they start"; }
              { action = "--memory <size>"; desc = "On the host only, change the soft RAM threshold for pmc.slice during this run (12G, 75%, none)"; }
              { action = "project shell"; desc = "For Android, select android in pm shell skill on the host. For other device or system builds use pm shell config builds on. Stop and reopen to apply"; }
              { action = "no systemd"; desc = "A host login without a systemd user session warns and runs like any program"; }
              { action = "exit status"; desc = "The command's"; }
            ];
          }
        ];
      }
      {
        name = "build";
        description = "Build the project into its builds/ folder.";
        usage = "pmc [<kind>] build [debug|release|test] [--ask] [-m [<machine>]] [--key <key>] [--output <folder>] [--module <app>] [--flavor <name>] [--memory <size>]";
        help = [
          {
            section = "Commands";
            items = [
              { action = "debug"; desc = "Debug APKs: <app>-<branch>-debug[-<abi>].apk (outside a branch folder <app>-v<version>-debug…)"; }
              { action = "release"; desc = "One signed ARM64 APK. Only publishing to Play builds an app bundle"; }
              { action = "test"; desc = "A release build under <id>.test, signed with the test app's key and installed beside the regular app"; }
              { action = "(nothing)"; desc = "Supply a variant or use --ask when several are available"; }
            ];
          }
          {
            section = "Other kinds";
            items = [
              { action = "debug, release"; desc = "The build system's own: CMAKE_BUILD_TYPE, --release, -Doptimize=ReleaseSafe, -c Release, …"; }
              { action = "release files"; desc = "Its programs and packages copied into builds/, named <name>-v<version> when the project has a version"; }
              { action = "not installed"; desc = "A tool that is missing runs in the project's nix develop shell (flake.nix) or nix-shell (shell.nix)"; }
            ];
          }
          {
            section = "Options";
            items = [
              { action = "-k, --key <key>"; desc = "The release key; without it, one from secrets/ (pmc sign -h says how)"; }
              { action = "-o, --output <folder>"; desc = "Somewhere other than the project's builds/"; }
              { action = "-m, --machine [<name>]"; desc = "Name a machine or use --ask to choose one"; }
              { action = "--module <app>"; desc = "Select the app to build. pmc remembers your choice"; }
              { action = "--flavor <name>"; desc = "Select a product flavor or all. pmc remembers your choice"; }
              { action = "--ask"; desc = "Ask for missing choices. Otherwise pmc stops and says what to supply"; }
              { action = "--memory <size|none>"; desc = "On the host only, change the soft RAM threshold for pmc.slice during this run (12G, 75%, none)"; }
            ];
          }
          {
            section = "On another machine";
            items = [
              { action = "which"; desc = "Picked from the Matrix's machines but this one: not a phone (\"system\": \"android\"), not one on the open internet"; }
              { action = "by git"; desc = "Push the branch to origin first. Only committed changes are built"; }
              { action = "where"; desc = "The project's branches/main on that machine switches to the branch and updates from origin"; }
              { action = "no project there"; desc = "pm clone makes it; a project folder Syncthing made gets branches/main cloned into it"; }
              { action = "built"; desc = "Uses that machine's pmc, secrets/, scripts/ and builds/. Only one remote build per project can run at once"; }
              { action = "with --ask"; desc = "In a terminal the build runs in tmux. Detach to leave it going or press Ctrl+C to stop it"; }
              { action = "back here"; desc = "The version it wrote (put back to git's there) and what it kept; the files come by Syncthing's builds/"; }
              { action = "secrets/, scripts/"; desc = "Sync them first or use --ask to review copying missing folders"; }
              { action = "needs"; desc = "SSH to it, pmc there as new as this one, and origin reachable from it; with no terminal here, no tmux"; }
            ];
          }
          {
            section = "Version";
            items = [
              { action = "local release"; desc = "Use the current version by default. Add --ask to change it"; }
              { action = "written"; desc = "Where the project keeps it: pubspec.yaml, the app's build.gradle(.kts), gradle.properties, the version catalog"; }
              { action = "-PversionName"; desc = "A build that reads its version from Gradle properties (Fenix) gets it on the command line"; }
              { action = "version code"; desc = "Follows the project's own scheme (2.1.0 -> …210100), or the old code + 1"; }
            ];
          }
          {
            section = "Test builds";
            items = [
              { action = "version"; desc = "<coming version>-test.<n>, the number the next one free; code 1000000000 + major·1000000 + minor·10000 + patch·100 + n"; }
              { action = "own switch"; desc = "A build that reads one (Dejavu's -PdejavuTest: id, name, icon) is picked once and kept"; }
              { action = "pmc's way"; desc = "Else .test after the app's id, even where its build sets the id in code; name and icon stay the app's"; }
              { action = "a test only"; desc = "A build that kept the app's own id is not saved: it would replace the app on testers' phones"; }
              { action = "one APK"; desc = "Only ARM64 native libraries are built. Apps without native libraries work too"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "a project's script"; desc = "build-<kind>-<variant> in its scripts/ builds instead of pmc, with the version pmc settled (pmc publish)"; }
              { action = "memory"; desc = "Build clients share a soft RAM threshold of ${cfg.pmc.buildMemory} (buildMemory) in pmc.slice"; }
              { action = "names"; desc = "<app>-v<versionName>, as GitHub releases and F-Droid expect; the git tag is v<versionName>"; }
              { action = "key first"; desc = "For a release the key is chosen before building, so a wrong password fails fast"; }
              { action = "outputs"; desc = "Gradle output metadata selects the ARM64 APK for the chosen flavor"; }
              { action = "Mozilla trees"; desc = "Build Gecko first when needed, then run Gradle through mach"; }
              { action = "Android SDK"; desc = "ANDROID_HOME and ANDROID_SDK_ROOT are made to agree with the SDK the build names, as Gradle demands"; }
              { action = "React Native"; desc = "Install required packages and sync the Capacitor web app first"; }
            ];
          }
        ];
      }
      {
        name = "build-publish";
        description = "Build once and publish only this run's files without questions.";
        usage = "pmc [<kind>] build-publish <test|release> [--key <key>] [--output <folder>] [--module <app>] [--flavor <name>] [--memory <size>]";
        help = [
          {
            section = "Destinations";
            items = [
              { action = "pmc apk build-publish test"; desc = "Send the new APKs to the matching test repository and run the project's publish-apk-test* scripts. Skip GitHub"; }
              { action = "pmc build-publish release"; desc = "Publish to GitHub for built-in kinds with a GitHub remote, your configured F-Droid app and the project's release publishers"; }
              { action = "project scripts"; desc = "Test runs publish-<kind>-test* scripts. Release skips test and debug scripts. The interactive F-Droid wizard stays separate"; }
            ];
          }
          {
            section = "Before running";
            items = [
              { action = "build"; desc = "Use local build options. Only the host accepts --memory. Set the key and any required PMC_ANSWER_* values in advance"; }
              { action = "version"; desc = "Android releases use a version branch and builds/release-X.Y.Z.json. Use pmc publish to select destinations"; }
              { action = "files"; desc = "Build scripts save files using output_dir or PMC_OUTPUT. Publishers get those paths in PMC_ANSWER_FILES and PMC_ANSWER_UPLOAD=y"; }
              { action = "GitHub"; desc = "Push the commit first. Android releases use v<version> and commit titles. Correct a release with pmc republish"; }
              { action = "errors"; desc = "Missing answers, no new files, no matching destination or a failed upload stop the command"; }
            ];
          }
        ];
      }
      {
        name = "run";
        description = "Build the project, start it, and show what it says.";
        usage = "pmc [<kind>] run [debug] [<device>] [--ask] [-- <argument>...]";
        help = [
          {
            section = "Arguments";
            items = [
              { action = "debug"; desc = "Run always uses the debug variant"; }
              { action = "<device>"; desc = "Use the only connected device. With several, give a serial from adb devices or use --ask"; }
              { action = "-- <argument>..."; desc = "Given to the program started (other kinds)"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "a project's script"; desc = "Use scripts/run-<kind>-debug when present and pass it the selected device"; }
              { action = "no device"; desc = "Connect a device first or use --ask to wait for one or set up Wi-Fi"; }
              { action = "Flutter"; desc = "flutter run --debug on that device: press q to quit"; }
              { action = "native"; desc = "Build the ARM64 debug APK with Gradle, install with adb and show logs until Ctrl+C"; }
              { action = "install refused"; desc = "Stops if replacing the app needs a decision. Use --ask to review it"; }
              { action = "other kinds"; desc = "Run cargo run, go run ., npm run dev or the built program. Add --ask to choose among several programs"; }
            ];
          }
        ];
      }
      {
        name = "sign";
        description = "Sign APKs or AABs you already have, replacing any old signature.";
        usage = "pmc sign [<apk|aab>...] [<key>] [--ask]";
        help = [
          {
            section = "Arguments";
            items = [
              { action = "<apk|aab>..."; desc = "The files; each signed copy is <name>-signed.apk (or .aab), in builds/"; }
              { action = "(no file)"; desc = "Set PMC_ANSWER_FILES to one path per line or use --ask to choose from builds/"; }
              { action = "<key>"; desc = "Same as --key; without one, the key is found as below"; }
            ];
          }
          {
            section = "How the key is found";
            items = [
              { action = "1. --key or <key>"; desc = "A keystore (.key .jks .keystore .p12), a key.properties, or a file name in secrets/"; }
              { action = "2. secrets/"; desc = "Check key.properties, then <app>.key, then other keystores. Use --key or --ask to choose among several"; }
              { action = "3. nothing found"; desc = "Supply the signing key. For a new app, --ask can create one in secrets/"; }
              { action = "GitHub"; desc = "Compare the signing certificate with the latest GitHub APK when available. A mismatch stops signing unless reviewed with --ask"; }
            ];
          }
          {
            section = "Environment";
            items = [
              { action = "ANDROID_KEYSTORE_PASSWORD"; desc = "Set the keystore password when using a bare keystore or enter it with --ask"; }
              { action = "ANDROID_KEY_ALIAS"; desc = "Which key in that keystore"; }
              { action = "ANDROID_KEY_PASSWORD"; desc = "That key's password (default: the keystore's)"; }
            ];
          }
        ];
      }
      {
        name = "test";
        description = "Upload a matching signed Android test or build the next one.";
        usage = "pmc test [--key <key>] [--module <app>] [--flavor <name>] [--ask]";
        help = [{
          section = "Test repository";
          items = [
            { action = "version"; desc = "On v2.3.0, choose the next 2.3.0-test.N before running the build script. Stop if the APK reports another version"; }
            { action = "separate apps"; desc = "Use # PMC_TEST_PER_VERSION=1 in build-apk-test.sh for a separate test app ID and test numbers on each version branch"; }
            { action = "fallback"; desc = "Set PMC_ANSWER_COMING=X.Y.Z if pmc cannot infer the upcoming version"; }
            { action = "signing"; desc = "Use the original test key. For an existing Android Debug certificate, set # PMC_APP_ID and # PMC_TEST_CERT_SHA256 in build-apk-test.sh. Debuggable APKs cannot be published"; }
            { action = "upload"; desc = "One signed ARM64 APK with its own test app ID. No production release or Play bundle"; }
            { action = "reuse"; desc = "An unchanged commit and matching saved APK keep the same test number. A new build takes the next number"; }
            { action = "history"; desc = "Keep the latest two test versions for the uploaded app ID and withdraw older ones"; }
            { action = "roadmap"; desc = "The shared publisher restores missing test APKs and updates the version column on the GitHub origin's <repo> Roadmap"; }
            { action = "local only"; desc = "pmc build test saves the test APK without uploading"; }
          ];
        }];
      }
      {
        name = "repo";
        description = "Manage the shared test and release repositories from any folder.";
        usage = "pmc repo <manage|edit|remove> [test|myrepo] [app-id] ... [--ask]";
        help = [
          {
            section = "Actions";
            items = [
              { action = "manage [test|myrepo] [app-id]"; desc = "Show uploaded apps and versions. Add --ask to pick a repository, app and action"; }
              { action = "edit <repo> <app-id> <title|summary|description> <text>"; desc = "Change the store listing. Quote text with spaces. Use --lang for a translation (default en-US). Put -- before text starting with a dash"; }
              { action = "edit <repo> <app-id> notes <version> <text>"; desc = "Change one build's notes without rebuilding its APK"; }
              { action = "remove <repo> <app-id> <version>..."; desc = "Withdraw versions from test or myrepo by name, test-N or Android code. Use all for the whole app. Add --ask to confirm before uploading"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "repositories"; desc = "test and myrepo. Read public indexes first, or use local copies when offline"; }
              { action = "changes"; desc = "Edits and removals sign and upload the index immediately. Test uploads refresh roadmap links. Use --ask to review first"; }
              { action = "index URLs"; desc = "PMC_FDROID_TEST_REPO_URL and PMC_FDROID_REPO_URL override automatic discovery"; }
              { action = "publisher"; desc = "Changes need synchronized repository files and scripts/publish-fdroid-manage.sh"; }
            ];
          }
        ];
      }
      {
        name = "publish";
        description = "Build a signed Android release and send it only to the selected destinations.";
        usage = "pmc publish <github|fdroid|myrepo|playstore|all>... [--version X.Y.Z] [--ask]  |  pmc publish [destination] --status";
        help = [
          {
            section = "Before building";
            items = [
              { action = "version"; desc = "Use a branch like v2.3.0, release/2.3.0 or 2.3.0, or override with --version 2.3.0"; }
              { action = "builds/release-2.3.0.json"; desc = "Required for every release, even with --output. Missing or invalid notes stop the build"; }
              { action = "example"; desc = ''{"version":"2.3.0","fdroid":{"en-US":"Export bookmarks."},"playstore":{"en-US":"Save your bookmarks."}}''; }
              { action = "notes"; desc = "Supply 1–500 characters per language. Use fdroid for myrepo and the app's fastlane/metadata/android/<locale>/changelogs/<code>.txt files"; }
              { action = "version code"; desc = "Check the selected stores, local build history and the shared repository index for earlier Android version codes"; }
              { action = "reuse"; desc = "Recheck the saved APK from the same clean commit and version. Play also needs a matching saved bundle. Republish always rebuilds"; }
              { action = "optional fields"; desc = "Add applicationId or a numeric versionCode when automatic detection needs help"; }
              { action = "key"; desc = "Use secrets/key.properties or --key. Check the previous signing certificate before uploading"; }
              { action = "--ask"; desc = "Allow questions for missing choices. Missing files still stop the build"; }
            ];
          }
          {
            section = "Destinations";
            items = [
              { action = "github"; desc = "Create vX.Y.Z with commit titles. Upload one ARM64 APK or the complete ARM32, ARM64 and x86_64 set from the release script or F-Droid"; }
              { action = "myrepo"; desc = "Send the APK and localized fdroid notes directly. Keep the latest two versions of this app"; }
              { action = "fdroid"; desc = "Open a GitLab merge request on fdroiddata. A first submission needs fdroid/<applicationId>.yml or builds/fdroid-<applicationId>.yml"; }
              { action = "reproducible builds"; desc = "Use pmc publish github fdroid together or put all matching signed APKs on the GitHub release first"; }
              { action = "Flutter splits"; desc = "Push the release version and base code in pubspec.yaml. The three-way F-Droid recipe builds ARM32, ARM64 and x86_64 in builds/fdroid/"; }
              { action = "Flutter paths"; desc = "For github fdroid, pmc uses the recipe's runner path privately and checks the path inside the signed APKs"; }
              { action = "GitLab fork"; desc = "Use your existing fdroiddata fork or create one. Set PMC_FDROID_FORK_ID to choose a specific fork by number"; }
              { action = "playstore"; desc = "Use the shared key-playstore vault entry to submit a signed AAB for review. The default track is production (PMC_PLAY_TRACK)"; }
              { action = "Play setup"; desc = "Import the service account JSON once with matrix vault key add playstore < secrets/playstore.json. Refresh other hosts with matrix vault pull"; }
              { action = "all"; desc = "Publish to all four stores. Multiple names separated by commas or spaces select a subset"; }
              { action = "--status"; desc = "Show releases, signing fingerprints, F-Droid pipelines and Play review status. No build, edit or upload"; }
            ];
          }
        ];
      }
      {
        name = "republish";
        description = "Rebuild the same public version with a higher Android version code.";
        usage = "pmc republish <github|fdroid|myrepo|all>... [--version X.Y.Z] [--ask]";
        help = [{
          section = "Corrections";
          items = [
            { action = "notes"; desc = "Reuse builds/release-X.Y.Z.json. The existing GitHub release text stays unchanged"; }
            { action = "github"; desc = "Move the tag to the corrected pushed commit and replace the single APK or all three processor builds"; }
            { action = "myrepo"; desc = "Send the new ARM64 APK directly and replace the old build of this version"; }
            { action = "fdroid"; desc = "Update the matching open request. For Flutter splits, push the increased base code and use pmc republish github fdroid"; }
            { action = "all"; desc = "Correct GitHub, myrepo and F-Droid. Google Play is always skipped"; }
          ];
        }];
      }
      {
        name = "fdroid";
        description = "Manual F-Droid metadata wizard. For automatic uploads use pmc publish fdroid.";
        usage = "pmc fdroid --ask [status|pr|forget]";
      }
    ];

    # ssh, tar and tmux: pmc build -m (flock is util-linux's, which every
    # mkApp tool has). ps: the Gradle and Kotlin daemons started outside pmc.
    # Project shells supply authenticated gh and glab wrappers on PATH.
    runtimeInputs = with pkgs; [ git curl diffutils gnused gawk gnugrep findutils openssh gnutar tmux procps ]
      ++ lib.optionals (!sandbox) [ gh glab ];

    preamble = ''
      PMC_VERSION="2.3.4"
      PMC_GITHUB="${publishers}/bin/pmc-github"
      PMC_PLAY="${publishers}/bin/pmc-play"
      PMC_FDROID="${publishers}/bin/pmc-fdroid"
      PMC_PROJECTS_ROOT="${cfg.projectsRoot}"
      PMC_BUILD_MEMORY="${cfg.pmc.buildMemory}"
      PMC_SHELL_PYTHON=${lib.escapeShellArg (if sandbox then "${pkgs.python3}/bin/python3" else "")}
      PMC_FDROID_REPO="''${PMC_FDROID_REPO:-${cfg.pmc.fdroidRepo}}"
      PMC_FDROID_TEST_REPO="''${PMC_FDROID_TEST_REPO:-${cfg.pmc.fdroidTestRepo}}"
      PMC_MACHINES=${lib.escapeShellArg (if sandbox then "" else buildMachines)}
      PMC_FALLBACK_PATH="${lib.makeBinPath (pmcFallbacks sandbox)}"
      FDROID_SUBMIT="${fdroidSubmit sandbox}/bin/fdroid-submit"
    '';

    text = import ./pmc-script.nix { };
  };
in
{
  imports = [ ../../../modules/home-manager/projects.nix ];   # home.projectsDirectory
  options.services.project-manager = {
    sandboxPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      internal = true;
      readOnly = true;
      default = [ (pmApp true) (pmcApp true) ];
      description = "Project commands for the OpenShell image.";
    };

    projectsRoot = lib.mkOption {
      type = lib.types.str;
      default = config.home.projectsDirectory;
      defaultText = lib.literalExpression "config.home.projectsDirectory (<home>/Projects)";
      description = ''
        Folder that holds all projects.
        New projects are made here by `pm clone`, `pm branch` looks here for
        the current project, and `pmc` finds a project's builds/ and secrets/
        here.
      '';
    };

    pmc.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Install `pmc`, which builds, runs, signs and publishes projects —
        Android apps, and what CMake, cargo, npm and the other usual build
        systems make — and sends apps to F-Droid.

        On where the ide-android, cli-android or cli-fdroid profile is
        imported (profiles/home; they turn it on): that is where the Android
        SDK, Flutter and fdroidserver it uses come from. Elsewhere it would
        bring a JDK for nothing.
      '';
    };

    pmc.buildMemory = lib.mkOption {
      type = lib.types.strMatching "[0-9]+(%|[KMGT])";
      default = "25%";
      example = "8G";
      description = ''
        Soft RAM threshold for build clients in pmc.slice.

        Set a percentage of RAM or a size (8G). Above this threshold the
        kernel throttles allocations and tries to reclaim memory. The group
        includes pmc limited commands and their Gradle and Kotlin daemons.
        The system Nix daemon has its own limits. pmc build --memory 12G
        changes only the client threshold during the run.
      '';
    };
    pmc.fdroidRepo = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/Opt/fdroid-repo";
      defaultText = lib.literalExpression "<home>/Opt/fdroid-repo";
      description = ''
        Your release repository for `pmc publish myrepo` and `pmc repo manage myrepo`. It holds
        apps/<app>.conf and .yml, config.yml and repo/. `pmc publish myrepo` puts a release in it
        through the scripts/publish-apk-release of the project that names
        PMC_FDROID_REPO, which takes the folder from it. PMC_FDROID_REPO, set
        before pmc runs, names another for one run.
      '';
    };

    pmc.fdroidTestRepo = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/Opt/fdroid-test-repo";
      defaultText = lib.literalExpression "<home>/Opt/fdroid-test-repo";
      description = ''
        Your test repository for `pmc test` and `pmc repo manage test`. The test command
        puts a test build in it through the scripts/publish-apk-test
        of the project that names PMC_FDROID_TEST_REPO. PMC_FDROID_TEST_REPO,
        set before pmc runs, names another for one run.
      '';
    };
  };

  config = {
    home.packages = [ (pmApp false) ] ++ lib.optional cfg.pmc.enable (pmcApp false);

    systemd.user.slices = lib.mkIf cfg.pmc.enable {
      pmc = {
        Unit.Description = "pmc build clients (soft RAM threshold ${cfg.pmc.buildMemory})";
        # The NixOS switch runs inside this slice. Restarting it would kill the switch.
        Unit.X-SwitchMethod = "keep-old";
        Slice = {
          MemoryHigh = cfg.pmc.buildMemory;
          MemorySwapMax = lib.mkDefault "4G";
        };
      };
    };
  };
}
