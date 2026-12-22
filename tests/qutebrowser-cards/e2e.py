"""End-to-end test of filling payment card forms from the vault
(modules/home-manager/apps/qutebrowser: card-fill.nix, page-fill.nix's
matrixFillCard, card-frame.nix) in a real, hidden qutebrowser.

How it works:
  1. Renders page-fill's script and the payment frame user script from Nix
     (nix-instantiate), and serves pages with card forms; every field tells
     the server its value when it changes, as a page's own script would see
     it.
  2. Fills each with a test card the way matrix-bitwarden does
     (`:jseval --file`, then matrixFillCard with the card in base64):
       - a form marked with autocomplete (cc-name, cc-number, cc-exp with
         "MM / YY", cc-csc), beside another form with a month list and a
         promo code, which must stay as they are;
       - a Turkish form: the number in four fields of four, the month and
         the year as lists (the year's known by its options only), CVV;
       - a payment form inside a frame of another site, with that frame
         focused (as when you click in it);
       - a form split over two frames of one site, beside a third frame of
         yet another site that must get nothing;
       - the same page with no frame focused: nothing goes anywhere.
  3. Checks the values the pages saw and what matrixFillCard said; exits 1
     when one failed (the work folder is kept then).

Run it outside Claude's sandbox (qutebrowser's IPC socket):
    python3 tests/qutebrowser-cards/e2e.py [--keep]
It needs qutebrowser and nix-instantiate; about half a minute.
"""

import base64
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import urllib.parse

HERE = os.path.dirname(os.path.abspath(__file__))
QUTE = os.path.abspath(os.path.join(HERE, "..", "..", "modules", "home-manager", "apps", "qutebrowser"))
REPORTS = []
LOCK = threading.Lock()
PORTS = {}

REPORTER = """<script>
document.addEventListener('change', function (e) {
  var el = e.target;
  fetch('/report?page=' + encodeURIComponent(location.pathname) + '&field=' + encodeURIComponent(el.name)
        + '&value=' + encodeURIComponent(el.value));
}, true);
</script>"""

MONTHS = "".join(f"<option value='{m:02d}'>{m:02d}</option>" for m in range(1, 13))
YEARS = "".join(f"<option value='{y}'>{y}</option>" for y in range(2025, 2036))
PAGES = {
    "/form-en": """<title>en</title><form>
      <input name=n1 autocomplete=cc-name><input name=n2 autocomplete=cc-number>
      <input name=n3 autocomplete=cc-exp placeholder="MM / YY"><input name=n4 autocomplete=cc-csc></form>
      <form><select name=birthmonth><option>1</option><option>3</option></select>
      <input name=promo placeholder="Promo code"></form>""",
    "/form-tr": """<title>tr</title><form>
      <label for=holder>Kart Üzerindeki İsim</label><input id=holder name=holder>
      <label>Kart Numarası <input name=k1 maxlength=4><input name=k2 maxlength=4>
      <input name=k3 maxlength=4><input name=k4 maxlength=4></label>
      <label>Son Kullanma Ay <select name=ay><option value="">Ay</option>""" + MONTHS + """</select></label>
      <select name=s2><option value="">-</option>""" + YEARS + """</select>
      <input name=cvv placeholder=CVV maxlength=3></form>""",
    "/frame-top": """<title>frame-top</title>
      <iframe id=f src="http://localhost:{port}/frame-inner" width=400 height=200></iframe>""",
    "/frame-inner": """<title>inner</title><form><input name=cardnumber placeholder="Card number">
      <input name=exp-date placeholder="MM/YY"><input name=cvc placeholder=CVC></form>""",
    "/split-top": """<title>split-top</title>
      <iframe id=a src="http://localhost:{port}/split-number"></iframe>
      <iframe id=b src="http://localhost:{port}/split-exp"></iframe>
      <iframe id=c src="http://127.0.0.1:{other}/split-other"></iframe>""",
    "/split-number": """<title>sn</title><input name=cardnumber placeholder="Card number">""",
    "/split-exp": """<title>se</title><input name=exp-date placeholder="MM / YY"><input name=cvc placeholder=CVC>""",
    "/split-other": """<title>so</title><input name=cardnumber placeholder="Card number">""",
}


class Pages(http.server.BaseHTTPRequestHandler):

    def do_GET(self):  # noqa: N802 - the http.server name
        path, _, query = self.path.partition("?")
        if path == "/report":
            with LOCK:
                REPORTS.append(dict(urllib.parse.parse_qsl(query)))
            self.send_response(204)
            self.end_headers()
            return
        page = PAGES.get(path, "<title>none</title>")
        body = (page.replace("{port}", str(PORTS["main"])).replace("{other}", str(PORTS["other"]))
                + REPORTER).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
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


def seen(page):
    """The last value each field of a page reported."""
    with LOCK:
        return {r["field"]: r["value"] for r in REPORTS if r.get("page") == page}


def main():  # noqa: C901 - one test, step by step
    keep = "--keep" in sys.argv
    if not shutil.which("qutebrowser") or not shutil.which("nix-instantiate"):
        print("Can't test: needs qutebrowser and nix-instantiate on PATH")
        return 1
    check = Checks()
    work = tempfile.mkdtemp(prefix="qb-cards-e2e-")
    qb = os.path.join(work, "qb")
    gm = os.path.join(qb, "config", "greasemonkey")
    os.makedirs(gm)
    fill = os.path.join(work, "page-fill.js")
    with open(fill, "w") as f:
        f.write(render("import ./page-fill.nix { }"))
    with open(os.path.join(gm, "matrix-card-frame.user.js"), "w") as f:
        f.write(render("import ./card-frame.nix { cardFill = import ./card-fill.nix { }; }"))
    with open(os.path.join(qb, "config", "config.py"), "w") as f:
        f.write("config.load_autoconfig(False)\nc.url.default_page = 'about:blank'\n"
                "c.url.start_pages = ['about:blank']\n")

    servers = []
    for key in ("main", "other"):   # another site: another port
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        PORTS[key] = server.server_address[1]
        servers.append(server)
    base = f"http://127.0.0.1:{PORTS['main']}"
    card = {"number": "4111 1111 1111 1111", "cardholder": "Ali Veli", "expMonth": "3", "expYear": "2027",
            "code": "123", "brand": "Visa"}
    call = 'jseval matrixFillCard("' + base64.b64encode(json.dumps(card).encode()).decode() + '")'

    steps = []
    t = 2000

    def step(delay, cmd):
        nonlocal t
        t += delay
        steps.append(f":later {t} {cmd}")

    for page in ("/form-en", "/form-tr"):
        step(0, f"open {base}{page}")
        step(2500, f"jseval --quiet --file {fill}")
        step(300, call)
        step(700, "nop")
    for page, frame in (("/frame-top", "f"), ("/split-top", "a")):
        step(500, f"open {base}{page}")
        step(3000, f"jseval --quiet document.getElementById('{frame}').focus()")
        step(300, f"jseval --quiet --file {fill}")
        step(300, call)
        step(1500, "nop")
    step(500, f"open {base}/frame-top")
    step(3000, f"jseval --quiet --file {fill}")
    step(300, call)
    step(1500, "quit")

    env = dict(os.environ, QT_QPA_PLATFORM="offscreen")
    env.pop("LD_LIBRARY_PATH", None)
    log = os.path.join(work, "qb.log")
    try:
        with open(log, "w") as f:
            code = subprocess.run(["qutebrowser", "--basedir", qb, "--no-err-windows", "--loglevel", "info",
                                   "-s", "qt.chromium.sandboxing", "disable-all"] + steps,
                                  stdout=f, stderr=subprocess.STDOUT, env=env, timeout=120, check=False).returncode
    finally:
        for server in servers:
            server.shutdown()
    with open(log, errors="replace") as f:
        said = [line.split("INFO: ", 1)[1].strip() for line in f if "INFO: Bitwarden:" in line]

    check(code == 0, "qutebrowser ran and quit", f"exit {code}")
    en = seen("/form-en")
    check(en == {"n1": "Ali Veli", "n2": "4111111111111111", "n3": "03 / 27", "n4": "123"},
          "a form marked with autocomplete: name, number, expiry as its MM / YY, code; "
          "the other form (a month list, a promo code) left as it was", en)
    tr = seen("/form-tr")
    check(tr == {"holder": "Ali Veli", "k1": "4111", "k2": "1111", "k3": "1111", "k4": "1111",
                 "ay": "03", "s2": "2027", "cvv": "123"},
          "a Turkish form: the number over four fields, the month and year lists, CVV", tr)
    inner = seen("/frame-inner")
    check(inner == {"cardnumber": "4111111111111111", "exp-date": "03/27", "cvc": "123"},
          "a payment form in a frame of another site, focused: filled there", inner)
    split = {**seen("/split-number"), **seen("/split-exp")}
    check(split == {"cardnumber": "4111111111111111", "exp-date": "03 / 27", "cvc": "123"},
          "a form split over two frames of one site: both filled", split)
    check(not seen("/split-other"), "a frame of yet another site beside them gets nothing", seen("/split-other"))
    check(said[:2] == ["Bitwarden: filled the card's number, name, expiry, code"] * 2
          and said[2:4] == ["Bitwarden: the card went to the payment form (a frame of another site)"] * 2
          and len(said) == 5 and said[4].startswith("Bitwarden: no card form here"),
          "what it said each time (with no frame focused: no card form, nothing sent)", said)

    print(f"\n{check.passed} passed, {check.failed} failed")
    if check.failed or keep:
        print(f"Kept: {work}")
    else:
        shutil.rmtree(work, ignore_errors=True)
    return 1 if check.failed else 0


if __name__ == "__main__":
    sys.exit(main())
