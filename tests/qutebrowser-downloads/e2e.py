"""End-to-end test of qutebrowser's downloads (modules/home-manager/apps/qutebrowser:
downloads-hook.nix, download-picker-hook.nix) in a real, hidden qutebrowser.

How it works:
  1. Renders the two hooks from Nix (nix-instantiate), with stand-ins for
     matrix-download (it writes down the request it gets: the address, the
     name, the cookies) and for the path picker (it says which path it was
     offered and "picks" one in a folder of the test's own), and a config.py
     with the workspaces plugin from this repo, as the module writes it.
  2. Run 1, fct on: a link to a file in a normal tab (a temporary container,
     as every tab of a space without a container), :download from that tab,
     and a link in a tab of a container of its own: each is handed to
     matrix-download, with the site's cookie the tab got.
  3. Run 2, on the same folder: a page of the container that sets no cookie:
     the download still carries the cookie, read from the container's
     cookies on disk.
  4. Run 3, fct off: qutebrowser keeps the downloads, and where to save them
     is asked in the path picker (with the folder and the file's name); the
     file lands where the picker said.
  5. XDG_RUNTIME_DIR and XDG_STATE_HOME point into the test's folder, so
     nothing of yours is touched. Prints each check; exits 1 when one failed
     (the work folder is kept then).

Run it outside Claude's sandbox (qutebrowser's IPC socket):
    python3 tests/qutebrowser-downloads/e2e.py [--keep]
It needs qutebrowser and nix-instantiate; about half a minute.
"""

import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
QUTE = os.path.abspath(os.path.join(HERE, "..", "..", "modules", "home-manager", "apps", "qutebrowser"))
PLUGIN = os.path.join(QUTE, "workspaces", "plugin")

LOG = []        # what the web server saw
LOCK = threading.Lock()


class Pages(http.server.BaseHTTPRequestHandler):

    def do_GET(self):  # noqa: N802 - the http.server name
        with LOCK:
            LOG.append((self.path, self.headers.get("Cookie") or ""))
        name = self.path.strip("/")
        if name.startswith("file-"):
            body = b"x" * 5000
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Disposition", f'attachment; filename="{name}.bin"')
        else:
            body = f'<title>{name}</title><a id=l href="/file-{name}">download</a>'.encode()
            self.send_response(200)
            if name.startswith("set-"):
                self.send_header("Set-Cookie", "login=yes; Max-Age=3600; Path=/; HttpOnly")
            self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class Checks:

    def __init__(self):
        self.failed = 0
        self.passed = 0

    def __call__(self, ok, what, detail=""):
        if ok:
            self.passed += 1
            print(f"  ok    {what}")
        else:
            self.failed += 1
            print(f"  FAIL  {what}" + (f"\n        {detail}" if detail else ""))


def render(expr):
    return subprocess.run(["nix-instantiate", "--store", "dummy://", "--readonly-mode", "--eval", "--raw",
                           "-E", expr], cwd=QUTE, check=True, capture_output=True, text=True).stdout


CONFIG = '''
config.load_autoconfig(False)
import sys
sys.path.insert(0, {pkgdir!r})
import workspaces
workspaces.setup(c, config, width=240)
c.url.default_page = "about:blank"
c.url.start_pages = ["about:blank"]
c.tabs.background = False
c.downloads.location.directory = {downloads!r}
'''


def run_qutebrowser(work, basedir, env, steps, label):
    args = ["qutebrowser", "--basedir", basedir, "--no-err-windows", "--config-py", os.path.join(work, "config.py"),
            "-s", "qt.chromium.sandboxing", "disable-all", "-s", "content.notifications.enabled", "false"]
    t = 0
    for delay, cmd in steps:
        t += delay
        args.append(f":later {t} {cmd}")
    args.append(f":later {t + 2000} quit")
    log = os.path.join(work, f"{label}.log")
    with open(log, "w") as f:
        code = subprocess.run(args, stdout=f, stderr=subprocess.STDOUT, env=env, timeout=120, check=False).returncode
    return code, log


def requests(work):
    """The requests the stand-in matrix-download got, in order."""
    found = []
    try:
        with open(os.path.join(work, "handed.jsonl")) as f:
            for line in f:
                found.append(json.loads(line))
    except OSError:
        pass
    return found


def picks(work):
    try:
        with open(os.path.join(work, "picker.log")) as f:
            return [line.split() for line in f.read().splitlines()]
    except OSError:
        return []


def errors_in(log):
    with open(log, errors="replace") as f:
        return [line.rstrip() for line in f if "Traceback" in line or "matrix downloads:" in line
                or "matrix download picker:" in line]


def main():  # noqa: C901 - one test, step by step
    keep = "--keep" in sys.argv
    if not shutil.which("qutebrowser") or not shutil.which("nix-instantiate"):
        print("Can't test: needs qutebrowser and nix-instantiate on PATH")
        return 1
    check = Checks()
    work = tempfile.mkdtemp(prefix="qb-downloads-e2e-")
    pkgdir = os.path.join(work, "pkg")
    downloads = os.path.join(work, "Downloads")
    picked = os.path.join(work, "Picked")
    runtime = os.path.join(work, "run")
    state = os.path.join(work, "state")
    for folder in (pkgdir, downloads, picked, state):
        os.makedirs(folder)
    os.makedirs(runtime, mode=0o700)
    os.symlink(PLUGIN, os.path.join(pkgdir, "workspaces"))

    stand_in = os.path.join(work, "matrix-download")
    with open(stand_in, "w") as f:
        f.write(f"#!{sys.executable}\nimport json, os, sys\n"
                f"request = json.load(open(sys.argv[1]))\nos.remove(sys.argv[1])\n"
                f"open({os.path.join(work, 'handed.jsonl')!r}, 'a').write(json.dumps(request) + '\\n')\n")
    picker = os.path.join(work, "picker")
    with open(picker, "w") as f:
        f.write(f'#!/bin/sh\necho "$1 $2 $3 $4" >> {work}/picker.log\n'
                f'printf "%s\\n" "{picked}/picked-$(basename "$4")" > "$5"\n')
    for program in (stand_in, picker):
        os.chmod(program, 0o755)
    hooks = (render(f'import ./downloads-hook.nix {{ program = "{stand_in}"; }}')
             + render(f'import ./download-picker-hook.nix {{ picker = "{picker}"; }}'))

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    with open(os.path.join(work, "config.py"), "w") as f:
        f.write(CONFIG.format(pkgdir=pkgdir, downloads=downloads) + hooks)
    env = dict(os.environ, QT_QPA_PLATFORM="offscreen", XDG_RUNTIME_DIR=runtime, XDG_STATE_HOME=state)
    env.pop("LD_LIBRARY_PATH", None)
    basedir = os.path.join(work, "qb")
    click = "jseval -q document.getElementById('l').click()"

    try:
        print("Run 1: fct on")
        code, log = run_qutebrowser(work, basedir, env, [
            (3000, f"open {base}/set-normal"),
            (1500, click),
            (1500, f"download {base}/file-command"),
            (1500, "ws-container-new Work"),
            (800, f"ws-open Work {base}/set-work"),
            (2000, click),
            # Shown at the restart (the one that loads then): a page that sets no cookie.
            (1500, f"ws-open Work {base}/plain-last"),
            (1500, "nop"),
        ], "run1")
        check(code == 0, "run 1: qutebrowser ran and quit", f"exit {code}")
        check(not errors_in(log), "run 1: no errors in the log", "\n        ".join(errors_in(log)[:5]))
        handed = {os.path.basename(r["url"]): r for r in requests(work)}
        normal = handed.get("file-set-normal")
        check(normal is not None, "a link's file in a normal tab (a temporary container) goes to fct", list(handed))
        check(normal and "\tlogin\tyes" in normal["cookies"],
              "with the cookie that tab got (HttpOnly too)", normal and normal["cookies"])
        check(normal and normal["name"] == "file-set-normal.bin" and normal["prompt"]
              and normal["referrer"].endswith("/set-normal"),
              "its name, the page it came from, and the question where to save it", normal)
        command = handed.get("file-command")
        check(command is not None and "\tlogin\tyes" in command["cookies"],
              ":download from that tab goes to fct, with its cookie", command)
        work_tab = handed.get("file-set-work")
        check(work_tab is not None and "\tlogin\tyes" in work_tab["cookies"],
              "a link in a tab of a container of its own goes to fct, with its cookie", work_tab)
        check(not os.listdir(downloads), "qutebrowser saved none of them itself", os.listdir(downloads))

        print("Run 2: started again (the container's cookies from disk)")
        before = len(requests(work))
        with LOCK:
            logged = len(LOG)
        code, log = run_qutebrowser(work, basedir, env, [
            (3500, f"ws-open Work {base}/plain-work"),
            (2500, click),
        ], "run2")
        check(code == 0, "run 2: qutebrowser ran and quit", f"exit {code}")
        with LOCK:
            set_again = [path for path, _ in LOG[logged:] if path.startswith("/set-")]
        check(not set_again, "no page that sets the cookie loaded in run 2", set_again)
        later = [r for r in requests(work)[before:] if r["url"].endswith("/file-plain-work")]
        check(later and "\tlogin\tyes" in later[0]["cookies"],
              "a page that sets no cookie: its download still has the container's cookie, from disk",
              later and later[0]["cookies"])

        print("Run 3: fct off (qutebrowser downloads, the path picker asks where)")
        os.makedirs(os.path.join(state, "matrix-download"), exist_ok=True)
        open(os.path.join(state, "matrix-download", "off"), "w").close()
        before = len(requests(work))
        code, log = run_qutebrowser(work, basedir, env, [
            (3500, f"open {base}/set-off"),
            (1500, click),
            (2500, f"download {base}/file-off-command"),
            (2500, "nop"),
        ], "run3")
        check(code == 0, "run 3: qutebrowser ran and quit", f"exit {code}")
        check(not errors_in(log), "run 3: no errors in the log", "\n        ".join(errors_in(log)[:5]))
        check(len(requests(work)) == before, "nothing goes to fct while it is off", requests(work)[before:])
        asked = picks(work)
        check(asked and asked[0][:3] == ["0", "0", "1"] and asked[0][3] == os.path.join(downloads, "file-set-off.bin"),
              "the path picker is asked, in save mode, with the folder and the file's name", asked)
        check(os.path.exists(os.path.join(picked, "picked-file-set-off.bin")),
              "the file lands where the picker said", os.listdir(picked))
        check(len(asked) == 2 and os.path.exists(os.path.join(picked, "picked-file-off-command")),
              ":download asks the path picker too", (asked, os.listdir(picked)))
    finally:
        server.shutdown()

    print(f"\n{check.passed} passed, {check.failed} failed")
    if check.failed or keep:
        print(f"Kept: {work}")
    else:
        shutil.rmtree(work, ignore_errors=True)
    return 1 if check.failed else 0


if __name__ == "__main__":
    sys.exit(main())
