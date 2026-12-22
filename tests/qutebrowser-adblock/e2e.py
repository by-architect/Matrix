"""End-to-end test of the adblock plugin's element hiding, in a real, hidden
qutebrowser (modules/home-manager/apps/qutebrowser/adblock-plugin).

How it works:
  1. Serves a page here, on localhost, with made-up ads a small test filter
     list names: by class and by id (the general rules, looked up from the
     page's names), one rule for this site only, one by attribute, one the
     page adds after 2.5 seconds (the later lookups), and plain content.
  2. Runs qutebrowser offscreen on a throwaway profile with the plugin from
     this repo and the test list (a file:// list, read by :adblock-update),
     opens the page and reads which parts are hidden (a :jseval, in the log).
  3. Runs it again with adblock off for the site (content.blocking.enabled
     with a URL pattern, as the runner's "Adblock off for this site"):
     nothing may be hidden then.
  4. Prints each check, exits 1 when one failed (keeping qutebrowser's logs).

Run it outside Claude's sandbox (qutebrowser needs its IPC socket):
    python3 tests/qutebrowser-adblock/e2e.py [--keep]
It needs qutebrowser on PATH and takes about half a minute.
"""

import http.server
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
PLUGIN = os.path.abspath(os.path.join(
    HERE, "..", "..", "modules", "home-manager", "apps", "qutebrowser", "adblock-plugin"))

FILTERS = """\
! Test list: one rule for each way the plugin hides.
##.test-ad-banner
###test-ad-id
##div[data-test-ad="1"]
##.late-test-ad
localhost##.site-only-ad
"""

PAGE = b"""<!doctype html><html><head><title>ads</title></head><body>
<div class="content">The page itself</div>
<div class="test-ad-banner">ad by class</div>
<div id="test-ad-id">ad by id</div>
<div data-test-ad="1">ad by attribute</div>
<div class="site-only-ad">ad for this site only</div>
<script>
setTimeout(() => {
  const late = document.createElement("div");
  late.className = "late-test-ad";
  late.textContent = "ad added later";
  document.body.appendChild(late);
}, 2500);
</script>
</body></html>"""

PROBE = """(() => {
  const shown = (sel) => {
    const el = document.querySelector(sel);
    return el ? getComputedStyle(el).display !== "none" : null;
  };
  return "ADBLOCK-PROBE " + JSON.stringify({
    content: shown(".content"), byClass: shown(".test-ad-banner"), byId: shown("#test-ad-id"),
    byAttribute: shown('[data-test-ad="1"]'), siteOnly: shown(".site-only-ad"),
    later: shown(".late-test-ad"),
  });
})()"""


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(PAGE)

    def log_message(self, *args):
        pass


def run(base, port, extra=""):
    """One qutebrowser run; returns the probe's answer and the log."""
    shutil.rmtree(base, ignore_errors=True)
    config = os.path.join(base, "config")
    os.makedirs(config)
    shutil.copytree(PLUGIN, os.path.join(config, "matrix_adblock"))
    filters = os.path.join(base, "filters.txt")
    with open(filters, "w") as f:
        f.write(FILTERS)
    probe = os.path.join(base, "probe.js")
    with open(probe, "w") as f:
        f.write(PROBE)
    with open(os.path.join(config, "config.py"), "w") as f:
        f.write(f"""config.load_autoconfig(False)
c.qt.chromium.sandboxing = "disable-all"
c.qt.args = ["disable-gpu"]
c.content.blocking.enabled = True
c.content.blocking.method = "adblock"
c.content.blocking.hosts.lists = []
c.content.blocking.adblock.lists = ["file://{filters}"]
{extra}
import matrix_adblock
matrix_adblock.setup(c, config, hide_elements=True, youtube=True)
""")
    env = dict(os.environ, QT_QPA_PLATFORM="offscreen")
    env.pop("LD_LIBRARY_PATH", None)  # a foreign one breaks QtWebEngine
    log = os.path.join(base, "qutebrowser.log")
    with open(log, "w") as out:
        subprocess.run(
            ["qutebrowser", "--basedir", base, "--no-err-windows", "--loglevel", "info",
             "about:blank", ":adblock-update",
             f":cmd-later 3000 open http://localhost:{port}/",
             f":cmd-later 13000 jseval --file {probe}",
             ":cmd-later 14500 quit"],
            stdout=out, stderr=subprocess.STDOUT, env=env, timeout=120, check=False)
    text = open(log).read()
    found = re.search(r"ADBLOCK-PROBE (\{.*\})", text)
    return (json.loads(found.group(1)) if found else None), text


def main():
    keep = "--keep" in sys.argv
    if shutil.which("qutebrowser") is None:
        print("qutebrowser is not on PATH")
        return 1
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    # Short: qutebrowser's IPC socket path lives under it (at most 108 bytes).
    root = tempfile.mkdtemp(prefix="qbad-")
    failed = []

    def check(name, ok):
        print(("ok    " if ok else "FAIL  ") + name)
        if not ok:
            failed.append(name)

    on, on_log = run(os.path.join(root, "on"), port)
    check("the page was read with adblock on", on is not None)
    if on:
        check("the page's own content stays", on["content"] is True)
        check("hidden by class (a general rule)", on["byClass"] is False)
        check("hidden by id (a general rule)", on["byId"] is False)
        check("hidden by attribute", on["byAttribute"] is False)
        check("hidden by the site's own rule", on["siteOnly"] is False)
        check("hidden when the page adds it later", on["later"] is False)
    check("no plugin errors", "matrix_adblock:" not in on_log)

    off, _ = run(os.path.join(root, "off"), port,
                 extra='config.set("content.blocking.enabled", False, "*://localhost/*")')
    check("the page was read with adblock off for the site", off is not None)
    if off:
        check("nothing hidden with adblock off for the site",
              all(off[k] is True for k in ("content", "byClass", "byId", "byAttribute", "siteOnly", "later")))

    server.shutdown()
    if failed and not keep:
        print(f"\nlogs kept in {root}")
    elif keep:
        print(f"\nfiles in {root}")
    else:
        shutil.rmtree(root, ignore_errors=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
