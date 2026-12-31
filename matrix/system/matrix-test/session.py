"""Choose a host once per shell/environment. Hold the reservation until shell exit."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
import fcntl
import getpass
import json
import os
from pathlib import Path
import re
import select
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time


PROFILES = ("minimal", "server", "desktop", "hyprland", "niri", "network")
DESKTOPS = ("desktop", "hyprland", "niri")
STARTS = ("start", "shell", "build", "run", "sync", "test")
GRAPHICAL = ("view", "share", "screenshot", "key", "click")
ACTIONS = ("start", "create", "shell", "build", "run", "sync", "test", "stop", "logs", "view",
           "key", "click", "screenshot", "snapshot", "restore", "destroy", "status", "list", "share")
NAME = re.compile("[a-z][a-z0-9_-]{0,39}")
SESSION = re.compile(r"([A-Za-z0-9_.-]+)-(?:" + "|".join(PROFILES) + r")(?:-[0-9]+)?")


def check(ok, message):
    if not ok:
        raise ValueError(message)


def read_reply(sock):
    # Never consume a byte of the SSH, SPICE or screenshot data after the reply.
    with sock.makefile("rb", buffering=0) as source:
        line = source.readline(65536)
    check(line.endswith(b"\n"), "Host closed the connection")
    result = json.loads(line)
    if "error" in result:
        raise ValueError(result["error"])
    return result


def connect(access, target, op="", timeout=10, **data):
    sock = socket.socket(socket.AF_UNIX)
    try:
        sock.settimeout(timeout)
        sock.connect(str(access / "control.sock"))
        check(target == "?" or re.fullmatch("[A-Za-z0-9_.-]{1,100}", target), "Invalid host")
        sock.sendall(target.encode() + b"\n")
        if op:
            sock.sendall(json.dumps(dict(data, target=target, op=op)).encode() + b"\n")
        return sock, read_reply(sock)
    except BaseException:
        sock.close()
        raise


def query(access, *args, **kwargs):
    sock, result = connect(access, *args, **kwargs)
    sock.close()
    return result


def candidates(access, profile):
    names = query(access, "?")
    def probe(host):
        try:
            return host, query(access, host, "probe", profile=profile, timeout=6)
        except (ValueError, OSError) as error:
            return host, {"error": str(error)}
    with ThreadPoolExecutor(max_workers=8) as pool:
        # Sorting is stable, so local wins a tie.
        return sorted(pool.map(probe, names), key=lambda pair: pair[1].get("score", -1), reverse=True)


def describe(entry):
    disk = f"{entry['target']}/{entry['name']}"
    agent = f"  agent={entry['agent']}" if entry.get("agent") else ""
    prefix = entry["session"] + "  " if entry.get("session") else ""
    return f"{prefix}{disk} ({entry['profile']}){agent}"


def inventory(hosts):
    for host, info in hosts:
        for name, profile in sorted(info.get("guests", {}).items()):
            yield dict(target=host, name=name, profile=profile,
                       phase=info["busy"].get(name, "stopped"),
                       **info.get("sessions", {}).get(name, {}))


def choose(prompt, choices):
    check(choices, f"No eligible {prompt.lower()} to select")
    result = subprocess.run(["fzf", "--no-multi", "--reverse", "--prompt", prompt + " > "],
                            input="".join(label + "\n" for label in choices), text=True, stdout=subprocess.PIPE)
    if result.returncode:
        sys.exit(result.returncode)
    label = result.stdout.rstrip("\n")
    check(label in choices, "Invalid selection")
    return choices[label]


def sessions(access, op):
    return [e for e in inventory(candidates(access, "minimal")) if e.get("session")
            and (op != "view" or e["profile"] in DESKTOPS and e["phase"] == "ready")]


def is_session_id(access, selector):
    # Keep custom names like review-desktop and arbitrary build arguments
    # usable unless the prefix really names a configured host.
    match = SESSION.fullmatch(selector)
    return match is not None and match[1] in query(access, "?")


def resolve_session(access, entries, selector):
    for e in entries:
        if e["session"] == selector:
            return e
    check(not is_session_id(access, selector), f"Session {selector} is no longer available")
    matches = [e for e in entries if selector in (e["name"], e.get("agent"), f"{e['target']}/{e['name']}")]
    check(matches, f"No matching session for {selector}. Try matrix-test list.")
    check(len(matches) == 1, "Ambiguous name. Use --pick or " + ", ".join(e["session"] for e in matches))
    return matches[0]


def pick_environment(access, op, node):
    choices = {}
    owned = [lease for _, lease in reservations()]
    for lease in owned:
        if node == 2 and lease["profile"] != "network":
            continue
        if op in GRAPHICAL and lease["profile"] not in DESKTOPS:
            continue
        if op != "destroy":
            choices["owned    " + describe(lease)] = lease.get("session") or f"{lease['target']}/{lease['name']}"
    if op in STARTS or op == "destroy":
        if op in STARTS:
            for profile in PROFILES:
                if node == 1 or profile == "network":
                    choices["auto     " + profile] = profile
        for entry in inventory(candidates(access, "minimal")):
            if entry["phase"] == "stopped" and (node == 1 or entry["profile"] == "network"):
                disk = f"{entry['target']}/{entry['name']}"
                choices[f"stopped  {disk} ({entry['profile']})"] = disk
    return choose("Environment", choices)


def process_start(pid):
    return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]


def state_root():
    owner = int(os.environ.get("MATRIX_TEST_OWNER", os.getppid()))
    birth = process_start(owner)
    root = Path("/tmp") / f"matrix-test-{os.getuid()}-{owner}-{birth}"
    root.mkdir(mode=0o700, exist_ok=True)
    check(root.is_dir() and not root.is_symlink() and root.stat().st_uid == os.getuid()
          and not root.stat().st_mode & 0o077, "Unsafe session directory")
    return root, owner, birth


def detach():
    os.setsid()
    with open(os.devnull, "r+b") as null:
        for fd in (0, 1, 2):
            os.dup2(null.fileno(), fd)
    os.chdir("/")


def watch(sock, root, owner, birth, folder, lock):
    # A separate process owns only this reservation. EOF or heartbeat loss
    # also releases the VM if the container or the route disappears.
    if os.fork():
        sock.close()
        return
    try:
        os.close(lock)
        detach()
        # pidfd reports exit even if the owner remains a zombie. Keep the
        # network connection alive without polling /proc every few seconds.
        try:
            owner_fd = os.pidfd_open(owner)
        except (AttributeError, OSError):
            owner_fd = None
        watched = [sock] if owner_fd is None else [sock, owner_fd]
        heartbeat = 0
        while process_start(owner) == birth:
            if time.monotonic() >= heartbeat:
                sock.sendall(b".")
                heartbeat = time.monotonic() + 25
            if select.select(watched, [], [], 2 if owner_fd is None else 25)[0]:
                break
    except OSError:
        pass
    finally:
        sock.close()
        shutil.rmtree(folder, ignore_errors=True)
        if not Path(f"/proc/{owner}").exists():
            try:
                root.rmdir()
            except OSError:
                pass
        os._exit(0)


def read_state(folder):
    return json.loads((folder / "lease").read_text())


@contextmanager
def lock_directory(root):
    lock = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        yield lock
    finally:
        os.close(lock)


def start(access, alias, profile, exact, create, node, agent):
    root, owner, birth = state_root()
    with lock_directory(root) as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        for folder, lease in reservations(alias, exact):
            check(not create, "This shell already owns that name")
            check(not agent or lease.get("agent") == agent, "This session already has a different agent name")
            check(node == 1 or lease["profile"] == "network", "Only network has a second node")
            return folder, lease
        check(exact or not is_session_id(access, alias), "This shell does not own that session ID")
        check(not exact or not reservations(alias), "This shell already selected another host for that name")
        print("matrix-test: checking available hosts…", file=sys.stderr)
        hosts = candidates(access, profile)
        if exact:
            hosts = [pair for pair in hosts if pair[0] == exact]
            check(hosts, "Unknown host")
        if alias not in PROFILES:
            matches = [(h, i["guests"][alias]) for h, i in hosts if alias in i.get("guests", {})]
            if create:
                check(not matches, "An environment with that name already exists")
            else:
                check(len(matches) == 1, "Use create NAME PROFILE or specify a unique HOST/NAME")
                exact, profile = matches[0]
                # A saved desktop may already have a base on a host without
                # a minimal image. Check capacity for the actual profile.
                hosts = [(exact, query(access, exact, "probe", profile=profile))]
        check(node == 1 or profile == "network", "Only network has a second node")
        folder = Path(tempfile.mkdtemp(dir=root, prefix=alias + "."))
        try:
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(folder / "id")],
                           check=True)
            key = " ".join((folder / "id.pub").read_text().split()[:2])
            errors = []
            for host, info in hosts:
                if not info.get("free"):
                    errors.append(host + ": " + info.get("error", "insufficient free resources"))
                    continue
                try:
                    sock, lease = connect(access, host, "acquire", profile=profile, key=key, create=create,
                                          agent=agent or os.getenv("MATRIX_TEST_AGENT") or default_agent(owner),
                                          name=alias if create or exact or alias not in PROFILES else None)
                except (OSError, ValueError) as error:
                    errors.append(f"{host}: {error}")
                    continue
                lease.update(target=host, profile=profile)
                (folder / "pending").write_text(json.dumps(lease))
                (folder / "pending").replace(folder / "lease")
                watch(sock, root, owner, birth, folder, lock)
                print(f"Reserved {describe(lease)} for this shell.", file=sys.stderr)
                return folder, lease
            raise ValueError("No host available. " + " | ".join(errors))
        except BaseException:
            shutil.rmtree(folder, ignore_errors=True)
            raise


def default_agent(owner):
    command = Path(f"/proc/{owner}/comm").read_text(errors="replace").strip()
    return command if command in ("claude", "codex") else None


def reservations(alias=None, exact=None):
    root, _, _ = state_root()
    result = []
    for folder in sorted(root.iterdir()):
        try:
            lease = read_state(folder)
            if exact:
                matches = (exact, alias) == (lease["target"], lease["name"])
            else:
                matches = not alias or alias == lease.get("session") or folder.name.startswith(alias + ".")
            if matches:
                result.append((folder, lease))
        except FileNotFoundError:
            continue
    return result


def wait_ready(access, lease):
    previous = None
    try:
        started = time.monotonic()
        limit = started + 1200
        next_update = started
        while time.monotonic() < limit:
            status = query(access, op="status", **lease)
            phase = status["phase"]
            if phase == "ready":
                return
            check(not status["problem"], status["problem"])
            now = time.monotonic()
            if phase != previous or now >= next_update:
                print(f"matrix-test: {phase}… ({int(now - started)}s elapsed)", file=sys.stderr)
                previous = phase
                next_update = now + 15
            time.sleep(5 if phase == "preparing" else 2)
        raise ValueError("Timed out waiting for guest SSH")
    except BaseException:
        print(f"Check matrix-test-vm.service on {lease['target']} for the startup log.", file=sys.stderr)
        try:
            query(access, op="stop", timeout=125, **lease)
        except (OSError, ValueError):
            pass
        raise


def live_wayland(runtime, name):
    if not name:
        return False
    path = runtime / name  # An absolute WAYLAND_DISPLAY overrides runtime.
    try:
        if not path.is_socket() or path.stat().st_uid != os.getuid():
            return False
        # A compositor that crashed can leave a socket with no listener.
        with socket.socket(socket.AF_UNIX) as probe:
            probe.settimeout(0.25)
            probe.connect(str(path))
        return True
    except OSError:
        return False


def desktop_settings(env):
    # Only copy display variables. Never source the user manager's output.
    try:
        result = subprocess.run(["systemctl", "--user", "show-environment"], env=env,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                text=True, errors="replace", timeout=3, check=True)
    except (OSError, subprocess.SubprocessError):
        return {}
    settings = {}
    for line in result.stdout.splitlines():
        key, _, value = line.partition("=")
        if key in ("WAYLAND_DISPLAY", "DISPLAY", "XAUTHORITY") and value:
            settings[key] = value
    return settings


def viewer_environment():
    env = os.environ.copy()
    env.pop("WAYLAND_SOCKET", None)  # Popen closes inherited descriptors.
    display = env.get("DISPLAY")
    wayland = env.get("WAYLAND_DISPLAY")
    if display and not display.startswith(":"):
        env.pop("WAYLAND_DISPLAY", None)
        env["GDK_BACKEND"] = "x11"
        return env  # Preserve explicit X11 forwarding.
    default = Path(f"/run/user/{os.getuid()}")
    runtime = Path(env.get("XDG_RUNTIME_DIR") or default)
    if not runtime.is_dir():
        runtime = default
    env["XDG_RUNTIME_DIR"] = str(runtime)
    current = live_wayland(runtime, wayland)
    if not current and os.getenv("SSH_CONNECTION") and not display and not wayland:
        raise ValueError("Run matrix-test view --pick locally on the graphical host.")
    settings = desktop_settings(env) if not current or not display else {}
    if not current:
        env.pop("WAYLAND_DISPLAY", None)
        wayland = settings.get("WAYLAND_DISPLAY")
        if not live_wayland(runtime, wayland):
            sockets = [p.name for p in runtime.glob("wayland-*")
                       if re.fullmatch(r"wayland-[0-9]+", p.name) and live_wayland(runtime, p.name)]
            wayland = sockets[0] if len(sockets) == 1 else None
    if settings.get("DISPLAY", "").startswith(":") and (not display or not current):
        env["DISPLAY"] = settings["DISPLAY"]
        if "XAUTHORITY" in settings:
            env["XAUTHORITY"] = settings["XAUTHORITY"]
    if wayland:
        env["WAYLAND_DISPLAY"] = wayland
        env["GDK_BACKEND"] = "wayland,x11"
    elif env.get("DISPLAY"):
        env["GDK_BACKEND"] = "x11"
    else:
        raise ValueError("No active display found. Run matrix-test view --pick in a fresh desktop terminal.")
    return env


def viewer(access, lease, log):
    check(shutil.which("remote-viewer"), "Run matrix-test view --pick in a graphical host terminal.")
    env = viewer_environment()
    if log:
        return serve_viewer(access, lease, env)

    # The relay owns the socket for the lifetime of the window. Detach both
    # together, keeping tickets in memory and the picker in the terminal.
    reader, ready = os.pipe()
    if os.fork():
        os.close(ready)
        with os.fdopen(reader, "rb") as pipe:
            check(pipe.read(1), "Could not launch viewer. Retry with --log for details.")
        return 0
    try:
        os.close(reader)
        detach()
        serve_viewer(access, lease, env, ready)
    finally:
        os._exit(0)


def serve_viewer(access, lease, env, ready=None):
    with tempfile.TemporaryDirectory() as folder, socket.socket(socket.AF_UNIX) as server:
        address = folder + "/spice"
        server.bind(address)
        server.listen()
        children = []
        proc = subprocess.Popen(["remote-viewer", "spice+unix://" + address], env=env)
        try:
            if ready is not None:
                os.write(ready, b"1")
                os.close(ready)
            while proc.poll() is None:
                if not select.select([server], [], [], 0.25)[0]:
                    continue
                with closing(server.accept()[0]) as viewer_conn:
                    dest, _ = connect(access, op="view", **lease)
                    with dest:
                        dest.setblocking(True)
                        pair = (viewer_conn.fileno(), dest.fileno())
                        children.append(subprocess.Popen(["socat", f"FD:{pair[0]}", f"FD:{pair[1]}"], pass_fds=pair))
            if proc.returncode and not children:
                print("matrix-test: Viewer exited before connecting. Try matrix-test view --pick "
                      "in a new graphical terminal outside tmux.", file=sys.stderr)
            return proc.returncode
        finally:
            for child in [proc, *children]:
                if child.poll() is None:
                    child.terminate()
                child.wait()


def inspect_session(access, op, entry, log):
    if op == "status":
        print(f"{describe(entry)}  {entry['phase']}  nodes={2 if entry['profile'] == 'network' else 1}")
        return 0
    # This sibling socket is only available on the host. Bind every SPICE
    # channel to the selected session, even if the disk is leased again.
    return viewer(access.with_name("matrix-test-view"),
                  {key: entry[key] for key in ("target", "name", "session")}, log)


def main(access, script, args):
    if args[0] == "_proxy":
        sock, _ = connect(access, op="ssh", node=int(args[2]), **read_state(Path(args[1])))
        sock.setblocking(True)
        sock.set_inheritable(True)
        os.execlp("socat", "socat", "STDIO", f"FD:{sock.fileno()}")
    node, pick, agent = 1, False, None
    while args and args[0] in ("--node", "--pick"):
        if args.pop(0) == "--pick":
            pick = True
        else:
            check(args and args[0] in ("1", "2"), "Expected --node 1 or --node 2 before action")
            node = int(args.pop(0))
    check(args or pick, "Specify an action after --node")
    op, *words = args or ["shell"]
    check(op in ACTIONS, "Unknown action. See matrix-test --help")
    log = op == "view" and "--log" in words
    if log:
        words.remove("--log")
    if op in ("start", "create") and "--agent" in words:
        index = words.index("--agent")
        check(index + 1 < len(words), "Specify an agent name")
        agent = words[index + 1]
        del words[index:index + 2]
        check(re.fullmatch("[a-zA-Z0-9][a-zA-Z0-9_.-]{0,63}", agent), "Invalid agent name")
    if words[:1] == ["--pick"] or op == "create" and "--pick" in words:
        words.remove("--pick")
        pick = True
    if op == "list":
        check(not words, "Unexpected arguments. See matrix-test --help")
        hosts = candidates(access, "minimal")
        if pick:
            hosts = [choose("Host", {host: (host, info) for host, info in hosts})]
        print("Profiles:", " ".join(PROFILES))
        for host, info in hosts:
            if "error" in info:
                print(host, "unavailable")
                continue
            print(f"{host}   {info['available']} MiB available for guests   {info['idle']:.1f} idle CPUs   "
                  f"{info['disk'] // 1024} GiB free")
            for entry in inventory([(host, info)]):
                print(f"  {describe(entry)}  {entry['phase']}")
        return 0
    if op == "view" and not pick and words == ["--ticket"]:
        host, name, ticket = getpass.getpass("View ticket: ").split("/")
        return viewer(access, dict(target=host, name=name, ticket=ticket), log)
    if op == "create":
        check(words, "Specify a name to create")
        if pick:
            check(len(words) == 1, "Use create NAME --pick to choose a profile")
            words.append(choose("Profile", {p: p for p in PROFILES if node == 1 or p == "network"}))
    elif pick and op in ("view", "status"):
        check(not words, "Use --pick without a session name")
        entries = sessions(access, op)
        entry = choose("Session", {describe(e) + "  " + e["phase"]: e for e in entries})
        return inspect_session(access, op, entry, log)
    elif pick:
        choice = pick_environment(access, op, node)
        if op == "test" and not words:
            words.append(choose("Test", {test: test for test in ("network", "visual")}))
        words = ["--env", choice, *words]
    all_owned = op in ("status", "stop") and not words
    alias, exact = "minimal", None
    # Preserve existing build arguments and arbitrary run commands. Use
    # --env NAME for custom names and -- to disambiguate a command like niri.
    if words[:1] == ["--env"]:
        check(len(words) >= 2, "Expected an environment name")
        alias, words = words[1], words[2:]
    elif words and (is_session_id(access, words[0]) or op != "test" and
                    (words[0] in PROFILES or op not in ("run", "build", "logs"))):
        alias = words.pop(0)
    if "/" in alias:
        exact, alias = alias.split("/", 1)
    if op in ("view", "status") and not all_owned and not reservations(alias, exact):
        check(not words, "Unexpected arguments. See matrix-test --help")
        selector = f"{exact}/{alias}" if exact else alias
        return inspect_session(access, op, resolve_session(access, sessions(access, op), selector), log)
    check(NAME.fullmatch(alias) or SESSION.fullmatch(alias), "Invalid environment name")
    if words[:1] == ["--"]:
        words.pop(0)
    if op == "destroy":
        check(exact and not words, "Specify the stopped environment as HOST/NAME")
        query(access, exact, op, name=alias, timeout=120)
        return 0
    profile = alias if alias in PROFILES else "minimal"
    if op == "create" and words:
        profile = words.pop(0)
        check(alias not in PROFILES or alias == profile, "Profile names are reserved")
    check(profile in PROFILES, "Unknown profile")
    if op in ("shell", "start", "stop", "create", "sync", "view", "share", "status"):
        check(not words, "Unexpected arguments. See matrix-test --help")
    if op == "run":
        check(words, "Specify a guest command")
    if op == "test":
        check(len(words) == 1, "Specify visual, network or a NixOS test file")
    if op in STARTS or op == "create":
        folder, lease = start(access, alias, profile, exact, op == "create", node, agent)
        profile = lease["profile"]
        wait_ready(access, lease)
    else:
        selected = reservations(None if all_owned else alias, exact)
        check(selected, "This shell has no matching reservation.")
        folder, lease = selected[0]
    if op in ("status", "stop"):
        errors = []
        for folder, lease in selected:
            name = describe(lease)
            try:
                result = query(access, op=op, timeout=125 if op == "stop" else 10, **lease)
                if op == "stop":
                    shutil.rmtree(folder, ignore_errors=True)
                    print(f"Released {name}")
                else:
                    print(f"{name}  {result['phase']}  nodes={result['nodes']}")
            except (OSError, ValueError) as error:
                errors.append(f"{name}: {error}")
        check(not errors, " | ".join(errors))
        return 0
    if op == "view":
        check(lease["profile"] in DESKTOPS, "This guest has no desktop")
        return viewer(access, lease, log)
    if op == "share":
        ticket = query(access, op=op, **lease)["ticket"]
        print(f"{lease['target']}/{lease['name']}/{ticket}")
        return 0
    if op in ("snapshot", "restore"):
        check(len(words) == 1 and NAME.fullmatch(words[0]), "Specify a snapshot name")
        query(access, op=op, label=words[0], timeout=1200, **lease)
        return 0
    if op in ("key", "click"):
        params = {"point": list(map(int, words))} if op == "click" else {"keys": words}
        query(access, op=op, node=node, **lease, **params)
        return 0
    if op == "screenshot":
        check(len(words) <= 1, "Specify a single output path")
        filename = words[0] if words else alias + ".png"
        sock, result = connect(access, op=op, node=node, timeout=30, **lease)
        with sock, sock.makefile("rb") as stream:
            data = stream.read(result["size"])
        check(data.startswith(b"\x89PNG\r\n\x1a\n") and len(data) == result["size"], "Incomplete screenshot")
        Path(filename).write_bytes(data)
        print(filename)
        return 0
    os.environ["MATRIX_TEST_PROFILE"] = "minimal" if profile == "network" else profile
    os.environ["MATRIX_TEST_LOGIN"] = str(folder / "id")
    os.environ["MATRIX_TEST_PROXY"] = shlex.join([sys.executable, "-I", __file__, str(access), script,
                                                   "_proxy", str(folder), str(node)])
    os.execlp("bash", "bash", "-euo", "pipefail", script, "start" if op == "create" else op, *words)


if __name__ == "__main__":
    try:
        sys.exit(main(Path(sys.argv[1]), sys.argv[2], sys.argv[3:] or ["shell"]))
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"matrix-test: {error}")
