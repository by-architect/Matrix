# GitHub watcher — posts news from GitHub repositories and GitLab projects into
# one Matrix room.
#
# How it works:
#   1. Every repository in `repos` (the host file lists them) is its own
#      Matrix user, named after the repository
#      (@github_<owner>_<repo>, shown as "<repo>", with the owner's GitHub
#      picture). They all post in one room.
#   2. Each repository says what to watch with switches: releases, tags,
#      commits, issues, pulls, merges, comments, reviews, stars (true/false;
#      commits can also name a branch). What it leaves out comes from
#      `defaults`. Repositories already watched under `issueCommentOwners`
#      also post issue comments.
#   3. GitLab projects go in `gitlab.projects`, each its own user
#      (@gitlab_<group>_<project>): merge requests, their pipelines and
#      comments, issues, a branch's pipelines. `author` narrows a project to
#      one person's merge requests (your F-Droid submissions on
#      fdroid/fdroiddata, say).
#   4. `follow` lists single pull requests, merge requests and issues (their
#      links) to follow closely, on GitHub or GitLab: state changes, comments
#      and reviews, pushes, checks or pipelines, and emoji reactions, posted
#      as the repository's (or project's) user.
#   5. A small program checks every switched-on item each 15 minutes, spread
#      out, and posts what is new. Everything watched is public; the tokens
#      (`token`, `gitlab.token`) only raise the limits.
#   6. A post's first line says who did what: "by-architect -> committed:
#      1a2b3c4", "-> tag: v1.0", "pipeline failed: merge request !51200", the
#      name in blue, the rest in green (red for a failure) and linked. The
#      message itself follows. The poster is the repository, so the
#      repository is not named again.
#   7. The bot is an appservice that only talks to Synapse, never the other
#      way round, so it can act as every repository user without passwords.
#
# Use it:      import it in a host: imports = [ …/modules/server/synapse/github.nix ];
# Settings:    repos, gitlab.projects and follow, in the host file; from the
#              vault, in the host file too: password (the seed of the bot's
#              tokens), and token and gitlab.token, which are optional.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.synapse.bridges.github;
  statePath = "${config.services.synapse.dataPath}/github";
  serverName = config.services.synapse.serverName;

  python = pkgs.python3.withPackages (ps: [ ps.aiohttp ]);

  # One directory, because the program imports the shared Matrix client from
  # beside itself.
  bridgeSrc = pkgs.runCommand "github-bridge-src" { } ''
    mkdir -p $out
    cp ${import ./github-script.nix { inherit pkgs; }} $out/bridge.py
    cp ${import ./matrix-client-lib.nix { inherit pkgs; }} $out/matrix_client.py
  '';

  # The appservice's two tokens, made from the bot's password so there is no
  # new secret to keep. Synapse and the bridge both get them from here.
  password = cfg.password;
  asToken = builtins.hashString "sha256" "matrix-github-as:${password}";
  hsToken = builtins.hashString "sha256" "matrix-github-hs:${password}";

  # url: null — Synapse sends this appservice nothing; the bridge only ever
  # calls Synapse. So the container never has to reach this host.
  registration = pkgs.writeText "github-registration.yaml" (builtins.toJSON {
    id = "github";
    url = null;
    as_token = asToken;
    hs_token = hsToken;
    sender_localpart = cfg.login;
    rate_limited = false;
    namespaces = {
      # GitLab's users get their own name start, and the namespace for it only
      # once there is a GitLab project: Synapse restarts when this file
      # changes.
      users = [ { exclusive = true; regex = "@${lib.escapeRegex cfg.userPrefix}.*:${lib.escapeRegex serverName}"; } ]
        ++ lib.optional (gitlabWatches != [ ] || gitlabFollows != [ ])
          { exclusive = true; regex = "@${lib.escapeRegex cfg.gitlab.userPrefix}.*:${lib.escapeRegex serverName}"; };
      aliases = [ ];
      rooms = [ ];
    };
  });

  # What can be switched on for a repository, and how it reads in messages.
  kinds = [ "releases" "tags" "commits" "issues" "pulls" "merges" "comments" "reviews" "stars" ];
  kindNames = {
    releases = "releases";
    tags = "tags";
    issues = "issues";
    pulls = "pull requests";
    commits = "commits";
    merges = "merges";
    comments = "comments";
    reviews = "code review comments";
    stars = "stars";
  };

  # The GitHub page each kind is about, for the log and the dry run.
  kindPages = {
    merges = "pulls?q=is%3Amerged";
    comments = "issues";
    reviews = "pulls";
    stars = "stargazers";
  };

  # Read from GitHub's API (the rest from its Atom feeds), and so counted
  # against its hourly limit.
  apiKinds = [ "issues" "pulls" "merges" "comments" "reviews" "stars" ];

  switchOption = default: what: lib.mkOption {
    type = lib.types.nullOr lib.types.bool;
    inherit default;
    description = "Post new ${what}.";
  };

  commitsOption = default: lib.mkOption {
    type = lib.types.nullOr (lib.types.either lib.types.bool lib.types.str);
    inherit default;
    example = "main";
    description = ''
      Post new commits: true for the default branch, or a branch name.
    '';
  };

  # One repository: "owner/repo", a link to it, or { repo, name, switches }.
  repoType = lib.types.coercedTo lib.types.str (repo: { inherit repo; }) (lib.types.submodule {
    options = {
      repo = lib.mkOption {
        type = lib.types.str;
        example = "NixOS/nixpkgs";
        description = "The repository, as owner/repo or https://github.com/owner/repo.";
      };
      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "nixpkgs";
        description = "Name its Matrix user shows, instead of the repository name.";
      };
      # null = take it from `defaults`.
      releases = switchOption null "releases";
      tags = switchOption null "tags";
      commits = commitsOption null;
      issues = switchOption null "issues (and their closes and reopens)";
      pulls = switchOption null "pull requests (and their merges and closes)";
      merges = switchOption null "merged pull requests only (pulls already includes them)";
      comments = switchOption null "comments on issues and pull requests";
      reviews = switchOption null "comments on the code of pull requests";
      stars = switchOption null "stars: who gave one, or round numbers on a popular repository";
    };
  });

  # One GitLab project: "group/project", a link to it, or { project, name,
  # author, switches }.
  projectType = lib.types.coercedTo lib.types.str (project: { inherit project; }) (lib.types.submodule {
    options = {
      project = lib.mkOption {
        type = lib.types.str;
        example = "fdroid/fdroiddata";
        description = "The project, as group/project (or group/sub/project) or a link to it.";
      };
      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "fdroiddata";
        description = "Name its Matrix user shows, instead of the project's last path part.";
      };
      author = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "by-architect";
        description = ''
          Only the merge requests (and issues) this GitLab user opened.

          Their pipelines and comments follow. Without it, every one of the
          project's counts, which on a busy project is a lot.
        '';
      };
      # null = take it from `gitlab.defaults`.
      mergeRequests = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Post merge requests opened, marked ready, merged, closed and reopened.";
      };
      pipelines = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Post when a pipeline of an open merge request passes, fails or is canceled.";
      };
      comments = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Post comments on the watched merge requests (and issues).";
      };
      issues = lib.mkOption {
        type = lib.types.nullOr lib.types.bool;
        default = null;
        description = "Post issues opened, closed and reopened.";
      };
      branchPipelines = lib.mkOption {
        type = lib.types.nullOr (lib.types.either lib.types.bool lib.types.str);
        default = null;
        example = "main";
        description = "Post the pipelines of the default branch (true) or of the branch named.";
      };
    };
  });

  # The old list format: one link per thing watched (still read from
  # `links`).
  linkType = lib.types.coercedTo lib.types.str (url: { inherit url; }) (lib.types.submodule {
    freeformType = lib.types.attrsOf lib.types.anything;   # an old "room" key is ignored
    options.url = lib.mkOption {
      type = lib.types.str;
      example = "https://github.com/NixOS/nixpkgs/releases";
      description = "Address of the GitHub page to watch.";
    };
  });

  # GitHub's own pages, which look like an owner in a link but are not one.
  reservedOwners = [
    "orgs" "users" "settings" "topics" "collections" "trending" "marketplace"
    "sponsors" "features" "apps" "notifications" "explore" "search"
  ];

  # Owner and repository out of "owner/repo" or a github.com link, with what
  # is left after them, or { error = "..."; }.
  splitRepo = text:
    let
      value = lib.trim text;
      match = builtins.match "(https?://(www[.])?github[.]com/)?([^?#]*)([?][^#]*)?(#.*)?" value;
      parts = lib.filter (part: part != "") (lib.splitString "/" (lib.elemAt match 2));
      owner = lib.elemAt parts 0;
      repo = lib.removeSuffix ".git" (lib.elemAt parts 1);
      bad = why: { error = "${value}: ${why}"; };
    in
    if match == null then bad "not a github.com link or owner/repo"
    else if lib.elemAt match 3 != null then bad "remove the part from \"?\" on; filters are not supported"
    else if builtins.length parts < 2 then bad "needs an owner and a repository, like owner/repo"
    else if builtins.elem owner reservedOwners || builtins.match "[A-Za-z0-9-]+" owner == null then bad "\"${owner}\" is not a GitHub user or organisation"
    else if builtins.match "[A-Za-z0-9._-]+" repo == null then bad "\"${repo}\" is not a repository name"
    else { error = null; inherit owner repo; rest = lib.drop 2 parts; };

  badBranch = branch: builtins.match "[A-Za-z0-9._/+-]+" branch == null || lib.hasInfix ".." branch;

  # One thing watched: a repository and a kind (and a branch for commits).
  mkWatch = { owner, repo, kind, branch ? null }: {
    error = null;
    inherit owner repo kind branch;
    # GitHub ignores case in owner and repository names, so this does too.
    # The same keys as before, so what was already posted is not posted again.
    key = lib.toLower "${owner}/${repo}" + ":${kind}" + lib.optionalString (branch != null) ":${branch}";
    repoKey = lib.toLower "${owner}/${repo}";
    url = "https://github.com/${owner}/${repo}/${kindPages.${kind} or kind}" + lib.optionalString (branch != null) "/${branch}";
    label = "${owner}/${repo} ${kindNames.${kind}}" + lib.optionalString (branch != null) " (${branch})";
  };

  # A repository entry into its watches (or one error).
  parseRepo = entry:
    let
      split = splitRepo entry.repo;
      pick = kind: if entry.${kind} != null then entry.${kind} else cfg.defaults.${kind};
      commits = pick "commits";
      # pulls already posts merges; merges alone is for repositories where
      # only those are wanted.
      on = lib.filter
        (kind:
          if kind == "commits" then commits != false
          else if kind == "merges" then pick "merges" && !(pick "pulls")
          else pick kind)
        kinds;
      watchOf = kind: mkWatch {
        inherit (split) owner repo;
        inherit kind;
        branch = if kind == "commits" && builtins.isString commits then commits else null;
      };
    in
    if split.error != null then [ split ]
    else if split.rest != [ ] then [ { error = "${entry.repo}: write just owner/repo and switch on what to watch (releases, tags, commits, issues, pulls, merges, comments, reviews, stars)"; } ]
    else if builtins.isString commits && badBranch commits then [ { error = "${entry.repo}: \"${commits}\" is not a branch name this can use"; } ]
    else if on == [ ] then [ { error = "${entry.repo}: every switch is off, so nothing would be watched"; } ]
    else map watchOf on;

  # An old-format link into one watch (or one error).
  parseLink = entry:
    let
      split = splitRepo entry.url;
      rest = split.rest;
      # Accept a feed's own address too: ".../releases.atom" is the same page.
      cleaned = if rest == [ ] then [ ] else lib.init rest ++ [ (lib.removeSuffix ".atom" (lib.last rest)) ];
      target =
        if cleaned == [ ] || cleaned == [ "releases" ] || cleaned == [ "releases" "latest" ] then { kind = "releases"; }
        else if cleaned == [ "tags" ] then { kind = "tags"; }
        else if cleaned == [ "issues" ] then { kind = "issues"; }
        else if cleaned == [ "pulls" ] then { kind = "pulls"; }
        else if lib.head cleaned == "commits" then { kind = "commits"; branch = lib.concatStringsSep "/" (lib.tail cleaned); }
        else null;
      branch = target.branch or "";
    in
    if split.error != null then split
    else if target == null then { error = "${entry.url}: cannot watch \"/${lib.concatStringsSep "/" cleaned}\""; }
    else if branch != "" && badBranch branch then { error = "${entry.url}: \"${branch}\" is not a branch name this can use"; }
    else mkWatch {
      inherit (split) owner repo;
      inherit (target) kind;
      branch = if branch == "" then null else branch;
    };

  parsed = lib.concatMap parseRepo cfg.repos ++ map parseLink cfg.links;
  badEntries = lib.filter (watch: watch.error != null) parsed;
  listedWatches = lib.filter (watch: watch.error == null) parsed;

  repeated = values: lib.unique (lib.filter (value: lib.count (other: other == value) values > 1) values);
  repeatedWatches = repeated (map (watch: watch.key) watches);

  # One Matrix user per repository, named by the repos entry if it has a name.
  repoEntries = lib.filter (entry: (splitRepo entry.repo).error == null) cfg.repos;
  nameOf = repoKey:
    let
      named = lib.findFirst
        (entry: entry.name != null && (let s = splitRepo entry.repo; in lib.toLower "${s.owner}/${s.repo}") == repoKey)
        null repoEntries;
    in if named != null then named.name else null;
  users = map
    (repoKey:
      let watch = lib.findFirst (w: w.repoKey == repoKey) null listedWatches;
      in {
        localpart = "${cfg.userPrefix}${lib.replaceStrings [ "/" ] [ "_" ] repoKey}";
        name = let named = nameOf repoKey; in if named != null then named else watch.repo;
        site = "github";
        inherit (watch) owner repo;
        key = repoKey;
      })
    (lib.unique (map (watch: watch.repoKey) listedWatches));

  # Only listed repositories get an extra watch. The regular comments watch
  # already reads the same feed, including pull request conversations.
  issueCommentOwners = map lib.toLower cfg.issueCommentOwners;
  watches = listedWatches ++ lib.concatMap
    (user:
      let watch = mkWatch { inherit (user) owner repo; kind = "comments"; };
      in lib.optional
        (builtins.elem (lib.toLower user.owner) issueCommentOwners
          && !(lib.any (w: w.key == watch.key) listedWatches))
        (watch // { issuesOnly = true; label = "${user.owner}/${user.repo} issue comments"; }))
    users;

  # --- GitLab ----------------------------------------------------------------

  # Host and path out of "group/project" or a link to the project (or to a
  # page inside it, which is cut at "/-/"), or { error = "..."; }.
  splitProject = text:
    let
      value = lib.trim text;
      match = builtins.match "(https?://([^/]+)/)?([^?#]*)([?][^#]*)?(#.*)?" value;
      linkHost = lib.elemAt match 1;
      parts = lib.filter (part: part != "")
        (lib.splitString "/" (lib.head (lib.splitString "/-/" (lib.elemAt match 2))));
      path = lib.removeSuffix ".git" (lib.concatStringsSep "/" parts);
      bad = why: { error = "${value}: ${why}"; };
    in
    if match == null then bad "not a GitLab link or group/project"
    else if lib.elemAt match 3 != null then bad "remove the part from \"?\" on; filters are not supported"
    else if builtins.length parts < 2 then bad "needs a group and a project, like group/project"
    else if lib.any (part: builtins.match "[A-Za-z0-9._-]+" part == null) parts then bad "\"${path}\" is not a project path"
    else { error = null; host = if linkHost != null then linkHost else cfg.gitlab.host; inherit path; };

  # One GitLab project entry into its watch (or one error). A project is
  # polled as one item: its parts share the merge request listing.
  parseProject = entry:
    let
      split = splitProject entry.project;
      pick = name: if entry.${name} != null then entry.${name} else cfg.gitlab.defaults.${name};
      switches = {
        mergeRequests = pick "mergeRequests";
        pipelines = pick "pipelines";
        comments = pick "comments";
        issues = pick "issues";
        branchPipelines = pick "branchPipelines";
      };
      anyOn = switches.mergeRequests || switches.pipelines || switches.comments
        || switches.issues || switches.branchPipelines != false;
      projectKey = lib.toLower "${split.host}/${split.path}";
      # The host is part of the user's name only when it is not the usual
      # one, so two instances' "group/project" cannot share a user.
      hostPart = lib.optionalString (split.host != cfg.gitlab.host)
        "${lib.replaceStrings [ "." ":" ] [ "_" "_" ] (lib.toLower split.host)}_";
    in
    if split.error != null then split
    else if entry.author != null && builtins.match "[A-Za-z0-9._-]+" entry.author == null
    then { error = "${entry.project}: \"${entry.author}\" is not a GitLab user name"; }
    else if builtins.isString switches.branchPipelines && badBranch switches.branchPipelines
    then { error = "${entry.project}: \"${switches.branchPipelines}\" is not a branch name this can use"; }
    else if !anyOn then { error = "${entry.project}: every switch is off, so nothing would be watched"; }
    else switches // {
      error = null;
      site = "gitlab";
      inherit (split) host path;
      inherit (entry) author;
      key = "gitlab:${projectKey}";
      url = "https://${split.host}/${split.path}";
      label = "${split.host}/${split.path}" + lib.optionalString (entry.author != null) " (by ${entry.author})";
      name = if entry.name != null then entry.name else lib.last (lib.splitString "/" split.path);
      localpart = "${cfg.gitlab.userPrefix}${hostPart}${lib.replaceStrings [ "/" ] [ "_" ] (lib.toLower split.path)}";
    };

  gitlabParsed = map parseProject cfg.gitlab.projects;
  gitlabBad = lib.filter (watch: watch.error != null) gitlabParsed;
  gitlabWatches = lib.filter (watch: watch.error == null) gitlabParsed;
  repeatedProjects = repeated (map (watch: watch.key) gitlabWatches);

  gitlabUsers = map
    (watch: {
      inherit (watch) localpart name site host path key;
    })
    gitlabWatches;

  # --- Following one thread ------------------------------------------------

  # A link to one pull request, merge request or issue into what follows it
  # (or { error = "..."; }). GitHub: github.com/<owner>/<repo>/pull/<n> or
  # /issues/<n>. GitLab: <host>/<group>/<project>/-/merge_requests/<n> or
  # /-/issues/<n>. Anything after the number (/files, #note_123) is ignored.
  parseFollow = text:
    let
      value = lib.trim text;
      github = builtins.match "https?://(www[.])?github[.]com/([^/?#]+)/([^/?#]+)/(pull|issues)/([0-9]+)([/?#].*)?" value;
      gitlab = builtins.match "https?://([^/]+)/([^?#]+)/-/(merge_requests|issues)/([0-9]+)([/?#].*)?" value;
      bad = why: { error = "${value}: ${why}"; };
    in
    if github != null then
      let
        owner = lib.elemAt github 1;
        repo = lib.removeSuffix ".git" (lib.elemAt github 2);
        number = lib.elemAt github 4;
        thread = if lib.elemAt github 3 == "pull" then "pull" else "issue";
        repoKey = lib.toLower "${owner}/${repo}";
      in
      if builtins.elem owner reservedOwners || builtins.match "[A-Za-z0-9-]+" owner == null then bad "\"${owner}\" is not a GitHub user or organisation"
      else if builtins.match "[A-Za-z0-9._-]+" repo == null then bad "\"${repo}\" is not a repository name"
      else {
        error = null;
        site = "github";
        inherit owner repo thread repoKey;
        number = lib.toInt number;
        key = "follow:${repoKey}#${number}";
        url = "https://github.com/${owner}/${repo}/${if thread == "pull" then "pull" else "issues"}/${number}";
        label = "${owner}/${repo} ${if thread == "pull" then "pull request" else "issue"} #${number}";
        localpart = "${cfg.userPrefix}${lib.replaceStrings [ "/" ] [ "_" ] repoKey}";
        name = let named = nameOf repoKey; in if named != null then named else repo;
      }
    else if gitlab != null then
      let
        host = lib.elemAt gitlab 0;
        path = lib.removeSuffix ".git" (lib.concatStringsSep "/" (lib.filter (part: part != "") (lib.splitString "/" (lib.elemAt gitlab 1))));
        number = lib.elemAt gitlab 3;
        thread = if lib.elemAt gitlab 2 == "merge_requests" then "mr" else "issue";
        # The same user as the project's own entry under "gitlab", if any.
        hostPart = lib.optionalString (host != cfg.gitlab.host)
          "${lib.replaceStrings [ "." ":" ] [ "_" "_" ] (lib.toLower host)}_";
        localpart = "${cfg.gitlab.userPrefix}${hostPart}${lib.replaceStrings [ "/" ] [ "_" ] (lib.toLower path)}";
        project = lib.findFirst (watch: watch.localpart == localpart) null gitlabWatches;
      in
      if builtins.length (lib.splitString "/" path) < 2 then bad "needs a group and a project before /-/"
      else if lib.any (part: builtins.match "[A-Za-z0-9._-]+" part == null) (lib.splitString "/" path) then bad "\"${path}\" is not a project path"
      else {
        error = null;
        site = "gitlab";
        inherit host path thread localpart;
        number = lib.toInt number;
        key = "follow:gitlab:${lib.toLower "${host}/${path}"}${if thread == "mr" then "!" else "#"}${number}";
        url = "https://${host}/${path}/-/${if thread == "mr" then "merge_requests" else "issues"}/${number}";
        label = "${host}/${path} ${if thread == "mr" then "merge request !" else "issue #"}${number}";
        name = if project != null then project.name else lib.last (lib.splitString "/" path);
      }
    else bad "not a link to a GitHub pull request or issue, or a GitLab merge request or issue";

  followParsed = map parseFollow cfg.follow;
  followBad = lib.filter (follow: follow.error != null) followParsed;
  follows = lib.filter (follow: follow.error == null) followParsed;
  githubFollows = lib.filter (follow: follow.site == "github") follows;
  gitlabFollows = lib.filter (follow: follow.site == "gitlab") follows;
  repeatedFollows = repeated (map (follow: follow.key) follows);

  # The users a followed thread posts as that no repository or project has
  # made already.
  followUsers =
    let
      known = map (user: user.localpart) (users ++ gitlabUsers);
      fresh = lib.filter (follow: !(builtins.elem follow.localpart known)) follows;
    in
    lib.attrValues (lib.listToAttrs (map
      (follow: lib.nameValuePair follow.localpart (
        { inherit (follow) localpart name site; }
        // (if follow.site == "github"
            then { inherit (follow) owner repo; key = follow.repoKey; }
            else { inherit (follow) host path; key = "gitlab:${lib.toLower "${follow.host}/${follow.path}"}"; })
      ))
      fresh));

  # What GitHub's API is asked each hour: one request per API-read item per
  # poll. 60 an hour per IP address without a token, 5000 with one, and even
  # a "not modified" answer counts. On top: a title or a merger looked up for
  # a post (at most 10 a poll, and only when there is something to post), and
  # a second request for stars when the count grew.
  apiWatches = lib.filter (watch: builtins.elem watch.kind apiKinds) watches;
  # A followed pull request costs about five a poll (see follow_github).
  apiPerHour = (builtins.length apiWatches + 5 * builtins.length githubFollows)
    * ((3600 + cfg.intervalSeconds - 1) / cfg.intervalSeconds);
  apiLimit = if cfg.token != "" then 5000 else 60;

  bridgeConfig = pkgs.writeText "github-bridge.json" (builtins.toJSON {
    # Not state.db: the old notifications bridge used that name here, with
    # different tables, and the two must never share a file.
    statePath = "${statePath}/state-links.db";
    homeserver = "http://127.0.0.1:${toString config.services.synapse.port}";
    inherit asToken serverName;
    sender = cfg.login;
    room = cfg.room;
    owners = map (u: "@${u}:${serverName}") cfg.owners;
    users = users ++ gitlabUsers ++ followUsers;
    links = map
      (watch: {
        inherit (watch) key url owner repo kind branch label;
        site = "github";
        user = "${cfg.userPrefix}${lib.replaceStrings [ "/" ] [ "_" ] watch.repoKey}";
      } // lib.optionalAttrs (watch.kind == "comments") { issuesOnly = watch.issuesOnly or false; })
      watches
    ++ map
      (watch: {
        inherit (watch) key url label site host path author;
        inherit (watch) mergeRequests pipelines comments issues branchPipelines;
        user = watch.localpart;
      })
      gitlabWatches
    ++ map
      (follow: {
        inherit (follow) key url label site thread number;
        kind = "follow";
        user = follow.localpart;
      } // (if follow.site == "github"
          then { inherit (follow) owner repo; }
          else { inherit (follow) host path; }))
      follows;
    githubToken = cfg.token;
    gitlab = { inherit (cfg.gitlab) host token; };
    avatars = cfg.avatars;
    intervalSeconds = cfg.intervalSeconds;
    fetchTimeout = cfg.fetchTimeout;
    initialItems = cfg.initialItems;
    userAgent = cfg.userAgent;
  });
in
{
  imports = [ ./. ];   # Synapse itself (this folder)

  options.services.synapse.bridges.github = {
    isAppservice = lib.mkOption {
      type = lib.types.bool;
      default = true;
      internal = true;
      readOnly = true;
      description = ''
        Always true: Synapse loads this bridge's registration.yaml.

        The registration has no URL, so Synapse never calls the bridge; it
        only lets the bridge post as each repository's user.
      '';
    };

    login = lib.mkOption {
      type = lib.types.str;
      default = "github";
      description = ''
        Matrix user name of the bot that makes the room.

        Only the part before the colon. The repositories post as their own
        users; this one only makes the room and invites them.
      '';
    };

    password = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        Seed of the appservice's two tokens: a long random text.

        Synapse and the bridge both get the tokens made from it, so there is
        no other secret to keep. The build stops while it is empty. Private:
        set it in the host file from the vault.
      '';
    };

    userPrefix = lib.mkOption {
      type = lib.types.str;
      default = "github_";
      description = ''
        Start of every repository user's name.

        A repository's user is @<prefix><owner>_<repo>, all lower case, for
        example @github_nixos_nixpkgs. Synapse keeps every name with this
        start for the bridge alone.
      '';
    };

    room = lib.mkOption {
      type = lib.types.str;
      default = "GitHub";
      description = ''
        Name of the one room every repository posts in.

        Changing it renames the room when the bridge next starts.
      '';
    };

    owners = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "admin" ];
      description = ''
        Matrix users invited to the room, as admins.

        User names only, without "@" or the server. The bot makes the room
        itself and cannot add people to it later, so this must not be empty.
      '';
    };

    issueCommentOwners = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        GitHub accounts whose watched repositories also post issue comments.

        Only repositories listed in `repos` or `links` qualify. Account names
        ignore case. An existing `comments` watch still covers both issues
        and pull requests with a single request.
      '';
    };

    avatars = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Give each repository's user the owner's GitHub picture.";
    };

    defaults = lib.mkOption {
      type = lib.types.submodule {
        options = {
          releases = lib.mkOption { type = lib.types.bool; default = true; description = "Post new releases."; };
          tags = lib.mkOption { type = lib.types.bool; default = false; description = "Post new tags."; };
          commits = lib.mkOption {
            type = lib.types.either lib.types.bool lib.types.str;
            default = false;
            description = "Post new commits: true for the default branch, or a branch name.";
          };
          issues = lib.mkOption { type = lib.types.bool; default = false; description = "Post new issues."; };
          pulls = lib.mkOption { type = lib.types.bool; default = false; description = "Post new pull requests."; };
          merges = lib.mkOption { type = lib.types.bool; default = false; description = "Post merged pull requests."; };
          comments = lib.mkOption { type = lib.types.bool; default = false; description = "Post comments on issues and pull requests."; };
          reviews = lib.mkOption { type = lib.types.bool; default = false; description = "Post comments on the code of pull requests."; };
          stars = lib.mkOption { type = lib.types.bool; default = false; description = "Post new stars."; };
        };
      };
      default = { };
      description = ''
        What a repository watches when it does not say.

        Releases only, unless set otherwise here.
      '';
    };

    repos = lib.mkOption {
      type = lib.types.listOf repoType;
      default = [ ];
      example = lib.literalExpression ''
        [
          "NixOS/nixpkgs"
          { repo = "hyprwm/Hyprland"; releases = false; tags = true; commits = "main"; }
        ]
      '';
      description = ''
        GitHub repositories to watch, each posting as its own Matrix user.

        Listed in the host file.
        Switches: releases, tags, commits (true or a branch), issues, pulls,
        merges, comments, reviews, stars. One left out (or null) comes from
        `defaults`. Releases, tags and commits are read from GitHub's Atom
        feeds; the rest from its API (see `token`).

        - issues, pulls: new ones, and closes, merges and reopens among the
          50 most recently changed.
        - merges: only merged pull requests, with who merged them. pulls
          already includes these, so merges counts only without pulls.
        - comments: comments on issues and pull requests, with the title of
          what they are on. reviews: comments on the code of pull requests.
          Comments by bots (CI, dependency updates) are left out.
        - stars: who gave each new star while the repository has up to a
          thousand (that needs the token, GitHub lists stargazers to
          logged-in callers only; without it, how many were added), and only
          round numbers ("reached 12,000 stars") above that. A count that
          has not changed since the last check is never posted, the first
          check included.
      '';
    };

    links = lib.mkOption {
      type = lib.types.listOf linkType;
      default = [ ];
      description = ''
        Old format: one GitHub page link per thing watched.

        Still read; use `repos` instead. A link
        ends with /releases, /tags, /issues, /pulls, /commits or
        /commits/<branch>, and posts as its repository's user.
      '';
    };

    token = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = ''
        GitHub token for its API, or "".

        Only raises the limit: everything watched is public. Without one
        GitHub allows 60 API requests an hour per IP address, with one 5000,
        and it is needed to see who gave a star. A token GitHub refuses
        (expired, revoked) is dropped with a warning in the log, and the
        watcher carries on without it. Any token works; it needs no scopes.
        Private: set it in the host file from the vault.
      '';
    };

    gitlab = {
      host = lib.mkOption {
        type = lib.types.str;
        default = "gitlab.com";
        description = ''
          GitLab instance a project without a link of its own is on.

          A project given as a full link (https://other.example/group/app)
          is read from that host instead. The token goes to this host only.
        '';
      };

      token = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = ''
          GitLab token, or "".

          Not needed for public projects, whose merge requests, pipelines and
          comments GitLab shows without one; it lets a private project be
          watched. One it refuses is dropped with a warning in the log.
          Private: set it in the host file from the vault.
        '';
      };

      userPrefix = lib.mkOption {
        type = lib.types.str;
        default = "gitlab_";
        description = ''
          Start of every GitLab project's Matrix user name.

          A project's user is @<prefix><group>_<project>, all lower case, for
          example @gitlab_fdroid_fdroiddata. Synapse keeps every name with
          this start for the bridge alone, once there is a GitLab project.
        '';
      };

      defaults = lib.mkOption {
        type = lib.types.submodule {
          options = {
            mergeRequests = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Post merge requests opened, marked ready, merged, closed and reopened.";
            };
            pipelines = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Post when a pipeline of an open merge request passes, fails or is canceled.";
            };
            comments = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = "Post comments on the watched merge requests (and issues).";
            };
            issues = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Post issues opened, closed and reopened.";
            };
            branchPipelines = lib.mkOption {
              type = lib.types.either lib.types.bool lib.types.str;
              default = false;
              description = "Post the pipelines of the default branch (true) or of the branch named.";
            };
          };
        };
        default = { };
        description = ''
          What a GitLab project watches when it does not say.

          Merge requests, their pipelines and comments, unless set otherwise
          here; issues and branch pipelines not.
        '';
      };

      projects = lib.mkOption {
        type = lib.types.listOf projectType;
        default = [ ];
        example = lib.literalExpression ''
          [
            { project = "fdroid/fdroiddata"; author = "by-architect"; }
            { project = "https://gitlab.com/group/app"; issues = true; branchPipelines = "main"; }
          ]
        '';
        description = ''
          GitLab projects to watch, each posting as its own Matrix user.

          Switches: mergeRequests, pipelines, comments, issues and
          branchPipelines (true for the default branch, or a branch name).
          One left out (or null) comes from `gitlab.defaults`.

          `author` narrows the merge requests (and issues) to the ones that
          person opened; pipelines and comments follow them. That is how a
          busy project stays readable: { project = "fdroid/fdroiddata";
          author = "<you>"; } follows your own submissions there, their
          pipelines and the reviewers' comments, and nothing else. Without
          it every merge request of the project counts.

          Pipelines are checked for the open merge requests among the 50
          most recently changed (ten at most); a failed one says which jobs
          failed. Comments come from the project's activity, one request for
          all of them; GitLab's own notes ("added 1 commit") are left out.
        '';
      };
    };

    follow = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "https://github.com/example/project/pull/42"
        "https://gitlab.com/example/project/-/merge_requests/42"
      ];
      description = ''
        Single pull requests, merge requests and issues to follow closely,
        as links.

        Each posts as its repository's (or project's) user, whether or not
        that repository is in `repos`. The first check posts one line of
        where it stands (open or merged, comments, checks, reactions); after
        that every change: comments and code comments, reviews and
        approvals, merges, closes, drafts, labels, pushes (one post per
        push), checks (GitHub) or pipelines (GitLab) passing or failing, and
        emoji reactions on it and on its comments (several at once are one
        post). A GitLab thread's comments need gitlab.token: GitLab hides
        them from callers without one. A GitHub pull request costs about
        five API requests a check, so it wants `token`.
      '';
    };

    intervalSeconds = lib.mkOption {
      type = lib.types.ints.between 60 86400;
      default = 900;
      description = ''
        How often each switched-on item is checked, in seconds.

        They are spread evenly over this time rather than checked all at
        once. Issues, pull requests, merges, comments, reviews and stars use
        GitHub's API, which allows 60 requests an hour per IP address without
        a token and 5000 with one; each costs 3600 / intervalSeconds of them
        (4 at the default), and a "not modified" answer counts too. When they
        run out, the bridge waits for GitHub's reset time. A GitLab project
        is one item too, though it may ask GitLab a few questions per turn.
      '';
    };

    fetchTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds to wait for one answer from GitHub.";
    };

    initialItems = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 1;
      description = ''
        How many existing items to post for a newly switched-on item.

        The newest ones are posted and the rest are marked as seen, so a new
        repository shows that it works without a flood. Zero posts nothing
        until something new appears.
      '';
    };

    userAgent = lib.mkOption {
      type = lib.types.str;
      default = "matrix-github-bridge";
      description = ''
        User-Agent sent to GitHub.

        GitHub refuses requests that have none.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.owners != [ ];
        message = ''
          synapse.bridges.github.owners is empty, so the room it makes would
          have nobody in it but the bot, and the bot cannot add people later.
          Set it, for example:
            bridges.github.owners = [ config.services.synapse.admin.username ];
        '';
      }
      {
        assertion = password != "";
        message = ''
          synapse.bridges.github needs its password (its tokens are made from
          it): a long random text in the vault, set in the host file:
            services.synapse.bridges.github.password = vault."<item>".password;
        '';
      }
      {
        assertion = parsed != [ ] || gitlabParsed != [ ] || followParsed != [ ];
        message = ''
          synapse.bridges.github has no repositories to watch. List them in the
          host file:
            services.synapse.bridges.github.repos = [ { repo = "NixOS/nixpkgs"; releases = true; } ];
        '';
      }
      {
        assertion = followBad == [ ];
        message =
          "synapse.bridges.github cannot follow these:\n"
          + lib.concatMapStrings (entry: "  - ${entry.error}\n") followBad
          + "Follow a link to one thread: https://github.com/<owner>/<repo>/pull/<n> (or /issues/<n>),\n"
          + "or https://gitlab.com/<group>/<project>/-/merge_requests/<n> (or /-/issues/<n>).";
      }
      {
        assertion = repeatedFollows == [ ];
        message =
          "synapse.bridges.github follows the same thread more than once: "
          + lib.concatMapStringsSep ", " (key: (lib.findFirst (follow: follow.key == key) null follows).label) repeatedFollows
          + ". Keep each link once.";
      }
      {
        assertion = gitlabBad == [ ];
        message =
          "synapse.bridges.github cannot watch these GitLab projects:\n"
          + lib.concatMapStrings (entry: "  - ${entry.error}\n") gitlabBad
          + "A project is \"group/project\" (or its link) with switches mergeRequests,\n"
          + "pipelines, comments, issues and branchPipelines (true or a branch).";
      }
      {
        assertion = repeatedProjects == [ ];
        message =
          "synapse.bridges.github watches the same GitLab project more than once: "
          + lib.concatMapStringsSep ", " (key: (lib.findFirst (watch: watch.key == key) null gitlabWatches).label) repeatedProjects
          + ". Keep each project once.";
      }
      {
        assertion = badEntries == [ ];
        message =
          "synapse.bridges.github cannot watch these:\n"
          + lib.concatMapStrings (entry: "  - ${entry.error}\n") badEntries
          + "A repository is \"owner/repo\" (or its github.com link) with switches\n"
          + "releases, tags, commits (true or a branch), issues and pulls.";
      }
      {
        assertion = repeatedWatches == [ ];
        message =
          "synapse.bridges.github watches the same thing more than once: "
          + lib.concatMapStringsSep ", " (key: (lib.findFirst (watch: watch.key == key) null watches).label) repeatedWatches
          + ". Keep each repository once (in repos or links, not both).";
      }
    ];

    warnings = lib.optional (apiPerHour > apiLimit) (
      "synapse.bridges.github: the ${toString (builtins.length apiWatches)} switches read from "
      + "GitHub's API (issues, pulls, merges, comments, reviews, stars) need about "
      + "${toString apiPerHour} requests an hour, but only ${toString apiLimit} are allowed "
      + (if cfg.token != "" then "with a token. " else "per IP address without a token. ")
      + "They will be checked less often than intervalSeconds says; "
      + (if cfg.token != "" then "raise it, or switch some off." else "set bridges.github.token (from the vault, in the host file), raise intervalSeconds, or switch some off.")
    );

    # 0755: the Synapse container (another user) reads registration.yaml here.
    systemd.tmpfiles.rules = [
      "d ${statePath} 0755 ${config.services.synapse.user} users -"
    ];

    # Synapse reads /data/github/registration.yaml (see default.nix) and will
    # not start without it, so it is put there first.
    systemd.services."matrix-server-synapse-github-registration" = {
      description = "Put the GitHub watcher's appservice registration in place";
      wantedBy = [ "multi-user.target" ];
      before = [ "docker-matrix-server-synapse.service" ];
      requiredBy = [ "docker-matrix-server-synapse.service" ];
      after = [ "systemd-tmpfiles-setup.service" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        install -D -m 0644 -o ${config.services.synapse.user} -g users ${registration} ${statePath}/registration.yaml
      '';
    };

    # Synapse reads registrations only when it starts.
    systemd.services."docker-matrix-server-synapse".restartTriggers = [ registration ];

    systemd.services."matrix-server-synapse-github" = {
      description = "GitHub watcher: public repository news into Matrix";
      wantedBy = [ "multi-user.target" ];
      after = [
        "docker-matrix-server-synapse.service"
        "network-online.target"
      ];
      wants = [ "network-online.target" ];
      restartTriggers = [ registration ];

      serviceConfig = {
        User = config.services.synapse.user;
        Group = "users";
        SyslogIdentifier = "matrix-github";
        ExecStart = "${python}/bin/python3 ${bridgeSrc}/bridge.py --config ${bridgeConfig}";
        Restart = "always";
        RestartSec = "60s";
      };
    };
  };
}
