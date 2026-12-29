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
#      place of pmc, asking with pmc's questions. `pmc apk build-publish test`
#      sends only the new build to testers without asking. `pmc publish` sends a
#      release where you pick: GitHub, your own F-Droid repository, a test
#      repository, F-Droid, the project's publish- scripts; `pmc publish
#      fdroid` is the F-Droid wizard (fdroid-submit.sh) on its own. `pmc
#      build -m` builds the branch on another of your machines
#      (the Matrix's machines, not a phone): its main branch folder there, switched
#      to the branch, into its builds/.
#      Each host build, and the Java, Gradle and other build tools it runs, is
#      in one systemd slice, pmc.slice: past their share of RAM
#      (`pmc.buildMemory`) builds run on swap, so they never take RAM from
#      your apps. `pmc limited <command>` runs any other command the same way.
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
    projectShell = !sandbox && (osConfig.services.t3code.projectHosts or [ ]) != [ ];
    # A local sandbox must never shadow an existing project action.
    projectActions = [ "list" "open" "claude" "resume" "codex" "t3" "pair" "add" "stop"
      "config" "package" "skill" "path" "env" "catalog" "live" "health" "connect" "pair-running" ];
    localShells = if sandbox then [ ] else lib.subtractLists (lib.optionals projectShell projectActions)
      (map (shell: shell.name) (osConfig.services.openshell.shells or [ ]));
  in printer.mkApp {
    name = "pm";
    description = "project + git shortcuts";
    usage = "pm <command> [args]";

    help = [
      {
        section = "Project";
        items = [
          { action = "clone [--depth <n>] <url|name>"; desc = "A project folder from a git URL (cloned) or a name (git init), and its tmux session — pm clone -h"; }
          { action = "new <name>"; desc = "Create a private GitHub repo with gh, then pm clone it"; }
          { action = "branch <branch-name>"; desc = "Branch off this tmux session's project in every branches* group, push it, rename the window"; }
          { action = "new branch <name>"; desc = "Run pm branch in a new tmux window for this project"; }
        ] ++ lib.optional (localShells != [ ])
          { action = "shell <name> [command ...]"; desc = "Open a local OpenShell sandbox or run a command in it. Choose one with matrix shell --pick"; }
        ++ lib.optionals projectShell [
          { action = "shell"; desc = "Open this folder in the project's OpenShell sandbox and connect T3 at the project root. Codex and Claude default to max effort"; }
          { action = "shell config [--project <name>]"; desc = "Show network, builds, packages, skills, variables and access"; }
          { action = "shell config network on|off"; desc = "Off keeps Claude and Codex model access and blocks the web, GitHub, GitLab and Android devices"; }
          { action = "shell config adb on|off"; desc = "Allow or disable the direct connection to Android devices when networking is on"; }
          { action = "shell config builds on|off"; desc = "Enable device and system builds in pmc. Local builds and checks work with it off (default). Stop and reopen after changing it"; }
          { action = "shell package add|remove|reset <name>…"; desc = "Change project packages, including defaults, on the selected machine"; }
          { action = "shell package list [--project <name>]"; desc = "Show required, default, added and removed packages"; }
          { action = "shell skill [--project <name>]"; desc = "Choose editable skills shared on this machine. Stop and reopen a running project after changing the selection"; }
          { action = "shell skill list|reset"; desc = "Show available and selected skills or clear the saved selection"; }
          { action = "shell path add a+r[wx] <source> [target]"; desc = "Share a file or folder with project shells. Use a-w to drop write access"; }
          { action = "shell path list|remove|reset [source]"; desc = "Show, remove or restore host shares, including the project itself"; }
          { action = "shell env set NAME=VALUE…"; desc = "Set non-secret project variables. Use env add NAME to copy a host value"; }
          { action = "shell env list|remove|reset [name]"; desc = "Show, remove or restore project variables"; }
          { action = "shell list [--host <machine>]"; desc = "List one shell per project on the selected machine"; }
          { action = "shell add [--pick]"; desc = "Add a project to the shared T3 page in your browser"; }
          { action = "shell [open|claude|t3|pair|stop] [--pick]"; desc = "Use this project or pick a machine and project. Pair prints a one-time link"; }
          { action = "shell codex [--pick]"; desc = "Start Codex. Paste an image with Ctrl+V on Wayland or from a configured SSH desktop. Use Alt+V inside pm shell"; }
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
          { action = "pm [<branch>]"; desc = "Merge <branch> into current, fetched fresh; ignores pull.rebase"; }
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

    runtimeInputs = [ pkgs.git pkgs.gnugrep pkgs.coreutils pkgs.tmux pkgs.gh pkgs.python3 ];

    preamble = ''
      PERSEPHONE_PROJECTS_ROOT="${cfg.projectsRoot}"
      PM_COMMIT_HELPER="${./pm_commit.py}"
      PM_PROJECT_SHELL=${if projectShell then "1" else "0"}
      PM_IN_SANDBOX=${if sandbox then "1" else "0"}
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
    fdroidserver
  ];

  fdroidSubmit = pkgs.runCommand "fdroid-submit" { nativeBuildInputs = [ pkgs.makeWrapper ]; } ''
    install -Dm644 ${./fdroid-submit.sh} $out/share/fdroid-submit/fdroid-submit.sh
    makeWrapper ${pkgs.bash}/bin/bash $out/bin/fdroid-submit \
      --add-flags $out/share/fdroid-submit/fdroid-submit.sh \
      --suffix PATH : ${lib.makeBinPath fdroidTools}
  '';

  # What pmc brings when this machine has none of its own, put after yours on
  # PATH: an adb that differs from the one Android Studio started kills its
  # server, and Gradle builds with whatever `java` comes first. apksigner
  # too, so a machine with no SDK yet can still check a release's key. The
  # other build tools (zipalign, aapt2) and flutter come from the SDK,
  # found the way Android Studio puts it (ANDROID_HOME).
  pmcFallbacks = with pkgs; [ android-tools apksigner openjdk python3 ];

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
  in printer.mkApp {
    name = "pmc";
    description = "Build, run, sign and publish the project you are in: an Android app, or what the usual build systems make.";
    usage = "pmc [<kind>] <action> [<variant>] [options]";

    help = [
      {
        section = "Actions";
        items = [
          { action = "build [debug|release|test]"; desc = "Into builds/: an app's APKs, a release's AAB too, signed; a test, the app under a .test id — pmc build -h"; }
          { action = "build-publish <test|release>"; desc = "Build once and publish only this run's files without questions — pmc build-publish -h"; }
          { action = "debug, release, test"; desc = "The same as pmc build debug, build release, build test"; }
          { action = "run [debug] [<device>]"; desc = "Built, installed on a phone or emulator and started, with its logs; other kinds started here — pmc run -h"; }
          { action = "sign [<apk|aab>...] [<key>]"; desc = "Sign APKs or AABs you already have, replacing any old signature — pmc sign -h"; }
          { action = "publish [<where>] [<file>...]"; desc = "A release, where you pick: GitHub, your F-Droid repository, a test repository, F-Droid, the project's scripts — pmc publish -h"; }
          { action = "publish fdroid"; desc = "The F-Droid wizard: send the app, or a new version of it, to F-Droid — pmc publish fdroid -h"; }
          { action = "scripts [<name>]"; desc = "The project's own scripts, each with what it does: pick one to run"; }
          { action = "limited <command>..."; desc = "Run another command through pmc, including local checks such as pmc limited ./gradlew test — pmc limited -h"; }
          { action = "forget"; desc = "Forget what pmc keeps for this project: the app, flavor, version, kind"; }
          { action = "version"; desc = "Which pmc this is"; }
        ];
      }
      {
        section = "Kinds";
        items = [
          { action = "(none named)"; desc = "Found by the project's files: an Android app first; asked once and kept when it could be several"; }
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
          { action = "publish- scripts"; desc = "One more place to publish to; the publish-apk-release and -test naming PMC_FDROID_REPO and PMC_FDROID_TEST_REPO publish those"; }
          { action = "test-<kind>-<what>"; desc = "The project's checks (test-apk-unit, test-xpi-e2e): pmc scripts runs them"; }
          { action = "no options"; desc = "A script asks what it needs with pmc's questions (it loads pmc), and takes PMC_ANSWER_* answers from pmc or you"; }
          { action = "how to write one"; desc = "${cfg.projectsRoot}/Common/docs/project-scripts.md, and the template in Common/templates"; }
        ];
      }
      {
        section = "Options";
        items = [
          { action = "-o, --output <folder>"; desc = "Where built and signed files go (default: the project's builds/)"; }
          { action = "-k, --key <key>"; desc = "The signing key: a keystore, a key.properties, or a file name in secrets/"; }
          { action = "-m, --machine [<name>]"; desc = "Build on another of your machines (not a phone), picked from a list unless named; into its builds/"; }
          { action = "--module <app>"; desc = "Which app of a build that has several (:fenix, app); kept for next time"; }
          { action = "--flavor <name>"; desc = "Which product flavor to build (fdroid, play), or all; kept for next time"; }
          { action = "--memory <size|none>"; desc = "On the host only, change the memory share while this runs (12G, 75%, none for all they need)"; }
          { action = "-- <argument>..."; desc = "What the program pmc run starts is given (pmc cargo run -- --help)"; }
          { action = "-h, --help"; desc = "Show this help, or a command's: pmc build -h"; }
        ];
      }
      {
        section = "Project folders";
        items = [
          { action = "branches*/<branch>/…"; desc = "Run inside a branch folder (of any branches* group): that branch's project"; }
          { action = "elsewhere in a project"; desc = "Its branch folder is asked for (picked by itself when there is one)"; }
          { action = "outside the projects"; desc = "The project in or above this folder, in its git repository; files go to ./builds"; }
          { action = "memory"; desc = "Builds, and the Gradle and Kotlin daemons, share ${cfg.pmc.buildMemory} of RAM; past it they run on swap, so your apps keep theirs"; }
          { action = "what is missing"; desc = "Is asked for: debug or release, the app, the files, a new version; the app and flavor only once"; }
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
      { name = "test repo"; path = cfg.pmc.fdroidTestRepo; desc = "A test repository for testers, published by the project script publish-apk-test that names PMC_FDROID_TEST_REPO, for the app its APP_ID= names ($PMC_FDROID_TEST_REPO names another)"; }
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
              { action = "their share"; desc = "Together they hold ${cfg.pmc.buildMemory} of RAM (services.project-manager.pmc.buildMemory); past it their memory goes to swap"; }
              { action = "swap"; desc = "zram first, then the disk, never limited: builds slow down instead of taking your apps' RAM, and are never stopped for it"; }
              { action = "daemons"; desc = "Host pmc also moves existing Gradle and Kotlin daemons into the group. Shell builds include the daemons they start"; }
              { action = "--memory <size>"; desc = "On the host only, change the memory share while this runs (12G, 75%, none for all they need)"; }
              { action = "project shell"; desc = "Local checks and builds run by default. For device and system builds, run pm shell config builds on from the host, stop the shell and reopen it"; }
              { action = "no systemd"; desc = "A host login without a systemd user session warns and runs like any program"; }
              { action = "exit status"; desc = "The command's"; }
            ];
          }
        ];
      }
      {
        name = "build";
        description = "Build the project into its builds/ folder.";
        usage = "pmc [<kind>] build [debug|release|test] [-m [<machine>]] [--key <key>] [--output <folder>] [--module <app>] [--flavor <name>] [--memory <size>]";
        help = [
          {
            section = "Commands";
            items = [
              { action = "debug"; desc = "Debug APKs: <app>-<branch>-debug[-<abi>].apk (outside a branch folder <app>-v<version>-debug…)"; }
              { action = "release"; desc = "APKs and an AAB, signed with your release key: <app>-v<version>[-<abi>].apk and .aab"; }
              { action = "test"; desc = "A test app for testers: the release build under <id>.test, beside the app, signed with your release key"; }
              { action = "(nothing)"; desc = "Asks which: pmc's own, and the variants of the project's build-<kind>-<variant> scripts"; }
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
              { action = "-m, --machine [<name>]"; desc = "Build on another of your machines, picked from a list unless named (below)"; }
              { action = "--module <app>"; desc = "The app, when the build has several; otherwise asked once and kept"; }
              { action = "--flavor <name>"; desc = "The product flavor, or all; otherwise asked once and kept"; }
              { action = "--memory <size|none>"; desc = "On the host only, change the memory share while this runs (12G, 75%, none for all they need)"; }
            ];
          }
          {
            section = "On another machine";
            items = [
              { action = "which"; desc = "Picked from the Matrix's machines but this one: not a phone (\"system\": \"android\"), not one on the open internet"; }
              { action = "by git"; desc = "The branch goes by origin: commits not pushed are offered to push; what is not committed is not built"; }
              { action = "where"; desc = "The project's branches/main there, switched to the branch and brought up to origin's (changes there: stash or stop)"; }
              { action = "no project there"; desc = "pm clone makes it; a project folder Syncthing made gets branches/main cloned into it"; }
              { action = "built"; desc = "By pmc there, as if you ran it there: its questions here, its secrets/, scripts/, builds/"; }
              { action = "in tmux"; desc = "A session there (pmc-<project>-<date>): Ctrl+C stops the build; closing this or detaching leaves it going, and pmc waits for it here"; }
              { action = "after"; desc = "Done: the session closes. Failed: it stays, showing why, and Enter brings you back. One build of a project there at a time"; }
              { action = "back here"; desc = "The version it wrote (put back to git's there) and what it kept; the files come by Syncthing's builds/"; }
              { action = "secrets/, scripts/"; desc = "The project's there, which Syncthing brings; when it has not, copying them from here is offered"; }
              { action = "needs"; desc = "SSH to it, pmc there as new as this one, and origin reachable from it; with no terminal here, no tmux"; }
            ];
          }
          {
            section = "Version";
            items = [
              { action = "asked"; desc = "A release asks whether to raise the version: a new name and code, suggested from the old ones"; }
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
              { action = "one APK"; desc = "Only the arm64 APK is kept (else the one for every ABI); Flutter compiles for arm64 only"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "a project's script"; desc = "build-<kind>-<variant> in its scripts/ builds instead of pmc, with the version pmc settled (pmc publish)"; }
              { action = "memory"; desc = "Never asked: builds share pmc.slice, ${cfg.pmc.buildMemory} of RAM (buildMemory); past it they slow down on swap, never stopped"; }
              { action = "names"; desc = "<app>-v<versionName>, as GitHub releases and F-Droid expect; the git tag is v<versionName>"; }
              { action = "key first"; desc = "For a release the key is chosen before building, so a wrong password fails fast"; }
              { action = "outputs"; desc = "Read from Gradle's output-metadata.json: every flavor and ABI the build makes"; }
              { action = "Mozilla trees"; desc = "Built with ./mach gradle; ./mach build first when Gecko is not built yet (asks). Only Gecko's ABI is kept"; }
              { action = "Android SDK"; desc = "ANDROID_HOME and ANDROID_SDK_ROOT are made to agree with the SDK the build names, as Gradle demands"; }
              { action = "React Native"; desc = "Capacitor and React Native: the JavaScript packages installed and the web app synced first (asks)"; }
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
              { action = "version"; desc = "Use the next free Android test number or the current release version. PMC_ANSWER_VERSION and PMC_ANSWER_CODE can supply the version"; }
              { action = "files"; desc = "Build scripts save files using output_dir or PMC_OUTPUT. Publishers get those paths in PMC_ANSWER_FILES and PMC_ANSWER_UPLOAD=y"; }
              { action = "GitHub"; desc = "Push the commit first. A new release uses v<version> and the changelog or commit titles. Existing files keep their contents"; }
              { action = "errors"; desc = "Missing answers, no new files, no matching destination or a failed upload stop the command"; }
            ];
          }
        ];
      }
      {
        name = "run";
        description = "Build the project, start it, and show what it says.";
        usage = "pmc [<kind>] run [debug|release|test] [<device>] [-- <argument>...]";
        help = [
          {
            section = "Arguments";
            items = [
              { action = "debug|release|test"; desc = "Which build: debug when not given; an app's release or test only through a scripts/run-apk-<variant>"; }
              { action = "<device>"; desc = "An id from `adb devices`; without one, the only device connected, or a choice"; }
              { action = "-- <argument>..."; desc = "Given to the program started (other kinds)"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "a project's script"; desc = "run-<kind>-<variant> in its scripts/ runs it instead of pmc; the device given goes to it"; }
              { action = "no device"; desc = "Waits for a phone to be plugged in, or connects one over Wi-Fi (pairing it first)"; }
              { action = "Flutter"; desc = "flutter run --debug on that device: press q to quit"; }
              { action = "native"; desc = "Built with Gradle, the APK for the device's ABI installed with adb, then its logcat until Ctrl+C"; }
              { action = "install refused"; desc = "Another key: offers to uninstall the old app first. A newer version: offers to install over it"; }
              { action = "other kinds"; desc = "cargo run, go run ., npm run dev, …, or the program the build made (asked once when there are several)"; }
            ];
          }
        ];
      }
      {
        name = "sign";
        description = "Sign APKs or AABs you already have, replacing any old signature.";
        usage = "pmc sign [<apk|aab>...] [<key>]";
        help = [
          {
            section = "Arguments";
            items = [
              { action = "<apk|aab>..."; desc = "The files; each signed copy is <name>-signed.apk (or .aab), in builds/"; }
              { action = "(no file)"; desc = "Picked from builds/: numbers from its list or paths, the newest file suggested"; }
              { action = "<key>"; desc = "Same as --key; without one, the key is found as below"; }
            ];
          }
          {
            section = "How the key is found";
            items = [
              { action = "1. --key or <key>"; desc = "A keystore (.key .jks .keystore .p12), a key.properties, or a file name in secrets/"; }
              { action = "2. secrets/"; desc = "key.properties, then <app>.key, then any keystore there (asks if several)"; }
              { action = "3. nothing found"; desc = "With nothing published yet, offers to make a new key in secrets/"; }
              { action = "GitHub"; desc = "The key of your newest GitHub release is read first: a different key is a warning"; }
            ];
          }
          {
            section = "Environment";
            items = [
              { action = "ANDROID_KEYSTORE_PASSWORD"; desc = "For a keystore without key.properties; otherwise it is asked"; }
              { action = "ANDROID_KEY_ALIAS"; desc = "Which key in that keystore"; }
              { action = "ANDROID_KEY_PASSWORD"; desc = "That key's password (default: the keystore's)"; }
            ];
          }
        ];
      }
      {
        name = "publish";
        description = "Publish a release where you pick: GitHub, your F-Droid repository, a test repository, F-Droid, the project's scripts.";
        usage = "pmc [<kind>] publish [github|repo|testrepo] [<file>...]";
        help = [
          {
            section = "Where";
            items = [
              { action = "(nothing)"; desc = "Picked from the places there are here, the likely ones suggested: numbers (1 3, 1-3), Enter takes them"; }
              { action = "github"; desc = "Only a GitHub release"; }
              { action = "repo"; desc = "Only your F-Droid repository (the release must be on GitHub already)"; }
              { action = "testrepo"; desc = "Only the test repository (a test build)"; }
              { action = "fdroid"; desc = "The F-Droid wizard on its own — pmc publish fdroid -h"; }
            ];
          }
          {
            section = "Steps";
            items = [
              { action = "0. what"; desc = "No files given: raise the version and build a release (pmc build -h), or pick files from builds/"; }
              { action = "1. signatures"; desc = "Every file must carry the release key; offers to sign one that does not"; }
              { action = "2. where"; desc = "Picked from GitHub, your F-Droid repository, the test repository, F-Droid and the project's publish-apk- scripts"; }
              { action = "3. GitHub"; desc = "Tag and title, notes, F-Droid's changelog when missing, the tag made and pushed, the upload (asks)"; }
              { action = "4. your repository"; desc = "Your own F-Droid repository: the version published with its script, or the app added first"; }
              { action = "5. test repository"; desc = "A test build for testers, its notes as what's new (notes/<version>.txt)"; }
              { action = "6. F-Droid"; desc = "Where the app stands on F-Droid and your open merge request, then the version sent with the F-Droid wizard"; }
              { action = "7. scripts"; desc = "Each publish- script picked, given the version, the tag and the files (PMC_ANSWER_VERSION, _TAG, _FILES)"; }
            ];
          }
          {
            section = "Where to";
            items = [
              { action = "a release"; desc = "GitHub, and your F-Droid repository and F-Droid where the app is: suggested"; }
              { action = "a test build"; desc = "Its id or version says so (.test, -test.1): the test repository suggested, or GitHub as a pre-release"; }
              { action = "test repository"; desc = "Offered when one of your projects has one whose script publishes this app"; }
              { action = "other kinds"; desc = "A GitHub release of files from builds/ (built first, if you say so), and the project's publish-<kind>- scripts"; }
              { action = "a project's own kind"; desc = "Its publish-<kind>-<variant> script (pmc xpi publish), asked which when it has several"; }
            ];
          }
          {
            section = "Release notes";
            items = [
              { action = "commit titles"; desc = "Each commit's first line since the release before (the highest version tag), oldest first, as \"- title\""; }
              { action = "left out"; desc = "#ids in front (#0, #12 #13), throwaway titles (wip, update), and history a merge brought in (Firefox)"; }
              { action = "changelog"; desc = "Plain text, without markdown headings; F-Droid shows 500 characters, so a longer one can be shortened in nvim"; }
              { action = "split builds"; desc = "The changelog is written for every versionCode F-Droid may publish: the APKs' own and its recipe's (10 * code + 1, …)"; }
            ];
          }
          {
            section = "Your F-Droid repository";
            items = [
              { action = "which"; desc = "${cfg.pmc.fdroidRepo} (pmc.fdroidRepo), published by the scripts/publish-apk-release of a project that names PMC_FDROID_REPO"; }
              { action = "an app in it"; desc = "Its apps/<app>.conf: the script runs with the app and version; ASSETS is changed to this release's file names first (asks)"; }
              { action = "a new app"; desc = "apps/<app>.conf and .yml are written: from F-Droid's recipe when it has one, the F-Droid wizard's answers, the release"; }
              { action = "store listing"; desc = "A new app needs fastlane/metadata/android/en-US at the release tag: the repository shows it"; }
            ];
          }
          {
            section = "Picking files";
            items = [
              { action = "the list"; desc = "builds/ newest first; the newest release's files are suggested (•), Enter takes them"; }
              { action = "1 3, 1-3"; desc = "Files by their numbers"; }
              { action = "paths"; desc = "Any other files, separated by spaces: ~ and globs work (builds/*.aab)"; }
            ];
          }
          {
            section = "Notes";
            items = [
              { action = "gh"; desc = "Needs the GitHub CLI, logged in: gh auth login"; }
              { action = "raise by default"; desc = "When the version is tagged already: a new release needs a higher one"; }
            ];
          }
        ];
        topics = [
          {
            name = "fdroid";
            description = "Send the app to F-Droid, or a new version of it, and follow how it is doing.";
            usage = "pmc publish fdroid [status|pr|forget] [options]";
            help = [
              {
                section = "Commands";
                items = [
                  { action = "(nothing)"; desc = "The wizard: the app's recipe into your fdroiddata fork, checked, pushed, and its merge request"; }
                  { action = "status [<app-id>]"; desc = "How each app's submission is doing: F-Droid, its merge request, pipeline and reviewers"; }
                  { action = "pr"; desc = "Pick a task that pushed its branch and open its merge request, nothing else"; }
                  { action = "forget"; desc = "Forget every remembered answer and every task (asks first; -y does not)"; }
                  { action = "forget --app <app-id>"; desc = "Forget one app's task"; }
                  { action = "forget --task <name>"; desc = "Forget one task, by the name the task list shows"; }
                ];
              }
              {
                section = "Options";
                items = [
                  { action = "-y, --yes"; desc = "Take everything it detects and do not ask; it stops only on problems"; }
                  { action = "--ask"; desc = "Also ask what it can work out about your repo itself"; }
                  { action = "--repo <path>"; desc = "The app's git checkout (default: the repo you are in)"; }
                  { action = "--app <app-id>"; desc = "The app: no task list first, its own task is picked up (pmc publish passes it)"; }
                  { action = "--build"; desc = "Also run the full `fdroid build` (slow)"; }
                  { action = "--rfp"; desc = "Open a Request For Packaging issue too (new apps)"; }
                  { action = "-n, --dry-run"; desc = "Everything except pushing, tagging and opening issues or merge requests"; }
                  { action = "--no-save"; desc = "Do not remember the answers for next time"; }
                ];
              }
              {
                section = "Notes";
                items = [
                  { action = "one task per app"; desc = "It follows the app from its first merge request through every update"; }
                  { action = "up to date"; desc = "The task list is checked first: a merged merge request, a version F-Droid has published"; }
                  { action = "an open merge request"; desc = "Yours for the app takes a new version too (renamed after it), rather than a second one beside it"; }
                  { action = "fdroidserver"; desc = "Checks run on its newest code: a checkout on this machine, or one it downloads"; }
                  { action = "glab"; desc = "Logged in, it opens the merge request and reads the reviewers' comments"; }
                  { action = "nothing leaves"; desc = "This machine without asking first, unless -y"; }
                  { action = "pmc fdroid"; desc = "The older name of pmc publish fdroid; still works"; }
                ];
              }
            ];
          }
        ];
      }
    ];

    # ssh, tar and tmux: pmc build -m (flock is util-linux's, which every
    # mkApp tool has). ps: the Gradle and Kotlin daemons started outside pmc.
    runtimeInputs = with pkgs; [ git gh curl gnused gawk gnugrep findutils openssh gnutar tmux procps ];

    preamble = ''
      PMC_VERSION="1.10.0"
      PMC_PROJECTS_ROOT="${cfg.projectsRoot}"
      PMC_BUILD_MEMORY="${cfg.pmc.buildMemory}"
      PMC_SHELL_PYTHON=${lib.escapeShellArg (if sandbox then "${pkgs.python3}/bin/python3" else "")}
      PMC_FDROID_REPO="''${PMC_FDROID_REPO:-${cfg.pmc.fdroidRepo}}"
      PMC_FDROID_TEST_REPO="''${PMC_FDROID_TEST_REPO:-${cfg.pmc.fdroidTestRepo}}"
      PMC_MACHINES=${lib.escapeShellArg (if sandbox then "" else buildMachines)}
      PMC_FALLBACK_PATH="${lib.makeBinPath pmcFallbacks}"
      FDROID_SUBMIT="${fdroidSubmit}/bin/fdroid-submit"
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
        How much RAM all builds together may hold before they run on swap.

        A percent of this machine's RAM, or a size (8G). Every build pmc
        runs (its own, the project scripts', `pmc limited <command>`) and the
        Gradle and Kotlin daemons they start share it, in the systemd slice
        pmc.slice. Past it the kernel moves their memory to swap (zram first,
        then the disk): builds slow down instead of taking RAM from your apps,
        and are never stopped for it. `pmc build --memory 12G` gives them
        more for one run.
      '';
    };
    pmc.fdroidRepo = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/Opt/fdroid-repo";
      defaultText = lib.literalExpression "<home>/Opt/fdroid-repo";
      description = ''
        Your own F-Droid repository: the folder with apps/<app>.conf and
        .yml, config.yml and repo/. `pmc publish repo` puts a release in it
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
        Your test repository, an F-Droid repository testers add. `pmc publish
        testrepo` puts a test build in it through the scripts/publish-apk-test
        of the project that names PMC_FDROID_TEST_REPO. PMC_FDROID_TEST_REPO,
        set before pmc runs, names another for one run.
      '';
    };
  };

  config = {
    home.packages = [ (pmApp false) ] ++ lib.optional cfg.pmc.enable (pmcApp false);

    # Where every build runs (pmc-script.nix, "memory: builds on swap"):
    # together they hold their share of RAM, and the rest goes to swap.
    systemd.user.slices = lib.mkIf cfg.pmc.enable {
      pmc = {
        Unit.Description = "pmc's builds: ${cfg.pmc.buildMemory} of RAM together, the rest on swap";
        Slice = {
          MemoryHigh = cfg.pmc.buildMemory;
          MemorySwapMax = "infinity";
        };
      };
    };
  };
}
