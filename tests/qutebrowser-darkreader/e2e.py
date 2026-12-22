"""End-to-end test of Dark Reader (darkreader.nix) in a real, hidden
qutebrowser.

How it works:
  1. Serves two pages here, and puts the two user scripts (the folder
     darkreader.nix builds, given as the argument) into a throwaway profile,
     with a config.py that runs the steps one after the other on precise
     timers (:later times all from the start drift and come out of order).
  2. /layers has layers made see-through with a variable, as Tailwind and
     Bootstrap write them: rgb(0 0 0 / var(--tw-bg-opacity, 1)) at 0, 0.5
     and 1, rgba(var(--bs-dark-rgb), var(--bs-bg-opacity)) at 1 and 0.25.
     Under Dark Reader each must keep its own (Vaultwarden's vault turned
     black when the one at 0 came out solid).
  3. /strict refuses inline scripts (Content Security Policy). Dark Reader's
     helper must run there all the same (it is a user script in the page's
     world): it shows as the page's document.styleSheets no longer being the
     browser's own. Turned off for the site (Alt+d), it must leave again.
  4. Prints each check, exits 1 when one failed (keeping the files).

Run it outside Claude's sandbox (qutebrowser needs its IPC socket):
    python3 tests/qutebrowser-darkreader/e2e.py <the folder darkreader.nix builds>
tests/qutebrowser-darkreader-test.sh builds that folder and runs this.
"""
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading

LAYERS = """<!doctype html>
<title>layers</title>
<style>
  body { background: #ffffff; color: #000000; }
  .bg-black { --tw-bg-opacity: 1; background-color: rgb(0 0 0 / var(--tw-bg-opacity, 1)); }
  .bg-opacity-0 { --tw-bg-opacity: 0; }
  .bg-opacity-50 { --tw-bg-opacity: 0.5; }
  .bs-dark { --bs-dark-rgb: 33, 37, 41; --bs-bg-opacity: 1;
             background-color: rgba(var(--bs-dark-rgb), var(--bs-bg-opacity)); }
  .bs-opacity-25 { --bs-bg-opacity: 0.25; }
  .cover { position: fixed; inset: 0; }
</style>
<p>The page under the layers.</p>
<div id="hidden" class="cover bg-black bg-opacity-0"></div>
<div id="half" class="bg-black bg-opacity-50">half</div>
<div id="solid" class="bg-black">solid</div>
<div id="bs" class="bs-dark">bootstrap</div>
<div id="bs25" class="bs-dark bs-opacity-25">bootstrap at 0.25</div>
"""

STRICT = """<!doctype html>
<title>strict</title>
<style>body { background: #ffffff; color: #000000; }</style>
<p>A page that refuses inline scripts.</p>
"""

# Run in qutebrowser's jseval world; the answer lands in its log.
ALPHA_JS = """(() => {
  const alpha = (id) => {
    const s = getComputedStyle(document.getElementById(id)).backgroundColor;
    const m = s.match(/\\/\\s*([\\d.]+)\\s*\\)$/) || s.match(/^rgba\\((?:[^,]+,){3}\\s*([\\d.]+)\\)$/);
    return m ? Number(m[1]) : (s === "transparent" ? 0 : 1);
  };
  return "DRTEST alpha " + JSON.stringify({
    hidden: alpha("hidden"), half: alpha("half"), solid: alpha("solid"),
    bs: alpha("bs"), bs25: alpha("bs25"),
    darkReaderStyles: document.querySelectorAll("style.darkreader").length,
  });
})()
"""

# Run in the page's own world.
HELPER_JS = """"DRTEST helper " + (String(Object.getOwnPropertyDescriptor(
  Document.prototype, "styleSheets").get).includes("[native code]") ? "absent" : "present")
"""


class Pages(http.server.BaseHTTPRequestHandler):

    def do_GET(self):  # noqa: N802 - the http.server name
        body = (STRICT if self.path.startswith("/strict") else LAYERS).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        if self.path.startswith("/strict"):
            self.send_header("Content-Security-Policy", "script-src 'self'")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def steps(base, work):
    """(delay in ms after the step before, command), run in qutebrowser."""
    alpha = os.path.join(work, "alpha.js")
    helper = os.path.join(work, "helper.js")
    return [(300, f"open {base}/layers"), (2500, f"jseval --file {alpha}"),
            (300, f"open {base}/strict"), (2500, f"jseval --file --world main {helper}"),
            (200, "jseval --quiet --world user darkReaderOff()"),
            (1500, f"jseval --file --world main {helper}"),
            (500, "quit")]


CONFIG = """config.load_autoconfig(False)
c.qt.chromium.sandboxing = "disable-all"
c.url.default_page = "about:blank"
c.content.javascript.log = {{"unknown": "info", "info": "info", "warning": "info", "error": "info"}}
from qutebrowser.api import cmdutils as _cmdutils
STEPS = {steps!r}


@_cmdutils.register(name="darkreader-test-run")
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
"""


def main():
    if len(sys.argv) != 2 or not os.path.isfile(os.path.join(sys.argv[1], "darkreader.user.js")):
        print("Give the folder darkreader.nix builds (with darkreader.user.js).", file=sys.stderr)
        return 2
    scripts = sys.argv[1]
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    # Short: qutebrowser's IPC socket path lives under it (at most 108 bytes).
    work = tempfile.mkdtemp(prefix="qbdark-")
    greasemonkey = os.path.join(work, "qb", "config", "greasemonkey")
    os.makedirs(greasemonkey)
    for name in os.listdir(scripts):
        shutil.copy(os.path.join(scripts, name), greasemonkey)
    with open(os.path.join(work, "alpha.js"), "w") as f:
        f.write(ALPHA_JS)
    with open(os.path.join(work, "helper.js"), "w") as f:
        f.write(HELPER_JS)
    cfg = os.path.join(work, "config.py")
    with open(cfg, "w") as f:
        f.write(CONFIG.format(steps=steps(base, work)))
    env = dict(os.environ, QT_QPA_PLATFORM="offscreen")
    env.pop("LD_LIBRARY_PATH", None)  # a foreign one breaks QtWebEngine
    log = os.path.join(work, "log")
    with open(log, "w") as f:
        code = subprocess.run(
            ["qutebrowser", "--basedir", os.path.join(work, "qb"), "--no-err-windows",
             "--loglevel", "info", "--config-py", cfg, ":later 2500 darkreader-test-run"],
            stdout=f, stderr=subprocess.STDOUT, env=env, timeout=120, check=False).returncode
    with open(log, errors="replace") as f:
        lines = f.read().splitlines()

    def answers(kind):
        mark = f"DRTEST {kind} "
        return [line[line.index(mark) + len(mark):] for line in lines if mark in line]

    failed = []

    def check(name, ok, got):
        print(("ok    " if ok else "FAIL  ") + name + ("" if ok else f"   got: {got}"))
        if not ok:
            failed.append(name)

    alpha = json.loads(answers("alpha")[0]) if answers("alpha") else {}
    check("Dark Reader is on (its styles are in the page)", alpha.get("darkReaderStyles", 0) > 0, alpha)
    for key, want, what in (("hidden", 0, "a Tailwind layer at bg-opacity 0 stays invisible"),
                            ("half", 0.5, "one at bg-opacity 50 stays half see-through"),
                            ("solid", 1, "one without bg-opacity stays solid"),
                            ("bs", 1, "a Bootstrap one at bg-opacity 1 stays solid"),
                            ("bs25", 0.25, "one at bg-opacity 0.25 keeps it")):
        got = alpha.get(key)
        check(what, isinstance(got, (int, float)) and abs(got - want) < 0.02, got)
    helper = answers("helper")
    check("on a page refusing inline scripts, Dark Reader's helper runs",
          helper[:1] == ["present"], helper)
    refused = [line for line in lines
               if "GM-Dark Reader" in line and ("Refused to execute" in line or "TrustedScript" in line)]
    check("and Dark Reader puts in no inline script for the page to refuse", not refused, refused[:2])
    check("turned off for the site, the helper leaves", helper[1:2] == ["absent"], helper)
    bad = [line for line in lines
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
