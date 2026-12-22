"""End-to-end test of Ctrl+L (:matrix-address-edit, address-hook.nix) in a
real, hidden qutebrowser.

How it works:
  1. Serves pages here and points three search shortcuts at them (DEFAULT, yy,
     gh with type=repositories), and writes a config.py with the hook, read
     from address-hook.nix with nix-instantiate, plus two test commands: one
     runs the steps one after the other on precise timers (:later times all
     from the start drift by up to 5% and come out of order), one writes what
     the command line holds.
  2. Ctrl+L on a page shows its address; on a search, its words (after yy, or
     alone for DEFAULT); on a near miss (gh with another type, DEFAULT words
     starting with a shortcut) the address again; on an empty tab nothing.
     Each time the part after ":open " must be selected, and typing over it
     then Enter must open the new text in the same tab.
  3. Prints each check, exits 1 when one failed (keeping the files).

Run it outside Claude's sandbox (qutebrowser needs its IPC socket):
    python3 tests/qutebrowser-address/e2e.py
It needs qutebrowser and nix-instantiate on PATH and takes about fifteen seconds.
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
HOOK_NIX = os.path.join(HERE, "..", "..", "modules", "home-manager", "apps",
                        "qutebrowser", "address-hook.nix")
HOOK = json.loads(subprocess.run(
    ["nix-instantiate", "--eval", "--strict", "--json", "--store", "dummy://",
     "-E", f"import {os.path.abspath(HOOK_NIX)} {{ }}"],
    capture_output=True, text=True, check=True).stdout)


class Pages(http.server.BaseHTTPRequestHandler):

    def do_GET(self):  # noqa: N802 - the http.server name
        body = f"<title>{self.path}</title><body>{self.path}</body>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def steps(base):
    """(delay in ms after the step before, command), run in qutebrowser."""
    def edit(url, label, first=1000):
        return [(300, f"open {url}"), (first, "matrix-address-edit"),
                (400, f"address-test-dump {label}"), (200, "mode-leave")]
    return (edit(f"{base}/page/plain", "plain", first=1200)
            + edit(f"{base}/ddg/?q=hello+world&ia=web", "default")
            + edit(f"{base}/results?search_query=lofi%20music", "yy")
            + edit(f"{base}/search?q=foo&type=code", "other-type")
            + edit(f"{base}/ddg/?q=yy+something", "default-shortcut-word")
            + [(300, f"open {base}/page/plain"), (1000, "matrix-address-edit"),
               (400, "fake-key -g new"), (300, "fake-key -g <Return>"),
               (1200, "address-test-dump replaced")]
            + edit("about:blank", "empty", first=800)
            + [(500, "quit")])


CONFIG = """config.load_autoconfig(False)
c.qt.chromium.sandboxing = "disable-all"
c.url.default_page = "about:blank"
c.url.searchengines = {{
    "DEFAULT": "{base}/ddg/?q={{}}",
    "yy": "{base}/results?search_query={{}}",
    "gh": "{base}/search?q={{}}&type=repositories",
}}
{hook}
import json as _json
from qutebrowser.api import cmdutils as _cmdutils
STEPS = {steps!r}


@_cmdutils.register(name="address-test-run")
@_cmdutils.argument("win_id", value=_cmdutils.Value.win_id)
def _run(win_id: int) -> None:
    from qutebrowser.commands import runners
    from qutebrowser.qt.core import QTimer, Qt
    runner = runners.CommandRunner(win_id)

    def step(i):
        if i < len(STEPS):
            delay, cmd = STEPS[i]
            QTimer.singleShot(delay, Qt.TimerType.PreciseTimer,
                              lambda: (runner.run_safely(cmd), step(i + 1)))
    step(0)


@_cmdutils.register(name="address-test-dump")
@_cmdutils.argument("win_id", value=_cmdutils.Value.win_id)
def _dump(label: str, win_id: int) -> None:
    from qutebrowser.utils import objreg
    line = objreg.get("status-command", scope="window", window=win_id)
    browser = objreg.get("tabbed-browser", scope="window", window=win_id)
    with open({out!r} + "/" + label + ".json", "w") as f:
        _json.dump({{"text": line.text(), "selected": line.selectedText(),
                    "tabs": browser.widget.count(),
                    "url": browser.current_url().toString()}}, f)
"""


def main():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    # Short: qutebrowser's IPC socket path lives under it (at most 108 bytes).
    work = tempfile.mkdtemp(prefix="qbaddr-")
    out = os.path.join(work, "out")
    os.makedirs(out)
    cfg = os.path.join(work, "config.py")
    with open(cfg, "w") as f:
        f.write(CONFIG.format(base=base, hook=HOOK, steps=steps(base), out=out))
    env = dict(os.environ, QT_QPA_PLATFORM="offscreen")
    env.pop("LD_LIBRARY_PATH", None)  # a foreign one breaks QtWebEngine
    log = os.path.join(work, "log")
    with open(log, "w") as f:
        code = subprocess.run(
            ["qutebrowser", "--basedir", os.path.join(work, "qb"), "--no-err-windows",
             "--config-py", cfg, ":later 2500 address-test-run"],
            stdout=f, stderr=subprocess.STDOUT, env=env, timeout=120, check=False).returncode

    def dump(label):
        try:
            with open(os.path.join(out, label + ".json")) as f:
                return json.load(f)
        except OSError:
            return None

    failed = []

    def check(name, ok, got):
        print(("ok    " if ok else "FAIL  ") + name + ("" if ok else f"   got: {got}"))
        if not ok:
            failed.append(name)

    d = dump("plain")
    check("a page: its address, selected",
          d and d["text"] == f":open {base}/page/plain" and d["selected"] == f"{base}/page/plain", d)
    d = dump("default")
    check("a DEFAULT search: only its words, selected",
          d and d["text"] == ":open hello world" and d["selected"] == "hello world", d)
    d = dump("yy")
    check("a yy search: 'yy' and its words, selected",
          d and d["text"] == ":open yy lofi music" and d["selected"] == "yy lofi music", d)
    d = dump("other-type")
    check("gh with another type: the address, not 'gh foo'",
          d and d["text"].startswith(f":open {base}/search?q=foo"), d)
    d = dump("default-shortcut-word")
    check("DEFAULT words starting with a shortcut: the address",
          d and d["text"].startswith(f":open {base}/ddg/"), d)
    d = dump("replaced")
    check("typing replaces it, Enter opens it in the same tab",
          d and d["url"].startswith(f"{base}/ddg/?q=new") and d["tabs"] == 1, d)
    d = dump("empty")
    check("an empty tab: just ':open '", d and d["text"] == ":open " and d["selected"] == "", d)
    with open(log, errors="replace") as f:
        bad = [line.rstrip() for line in f
               if "Traceback" in line or "ERROR:" in line and "chromium" not in line.lower()]
    check("no errors in qutebrowser's log", not bad, bad[:5])

    server.shutdown()
    if failed:
        print(f"\nqutebrowser exited {code}; files kept in {work}")
        return 1
    shutil.rmtree(work, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
