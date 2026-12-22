# autofill-hook — the part of qutebrowser's config.py that opens the vault's
# menus by themselves, when the page script autofill-watch.nix asks for one.
#
# Returns Python text; default.nix adds it to config.py
# (programs.qutebrowser.extraConfig). How it works:
#   1. matrix-autofill.user.js says what happened in a console message,
#      "matrix-autofill:" and JSON: a login, sign-up, one-time code or
#      payment card field was focused, a passkey is asked for, or a login was
#      sent.
#   2. This catches those messages before qutebrowser logs them (so a sent
#      login is never written anywhere), finds the tab they came from, and in
#      the tab that is shown runs `spawn --userscript matrix-bitwarden auto-…`.
#      The site's address is the tab's, from qutebrowser, never the page's.
#   3. A sent login goes to matrix-bitwarden in a file of this user's in
#      memory (0600), never on a command line.
#   4. One menu at a time: none while matrix-bitwarden shows one (its
#      menu.lock), and the same kind not twice within two seconds.
#   5. Only in the window you are in: when qutebrowser's window is not the
#      focused one, the newest request waits, and its menu opens when you
#      come back to that window, if the same tab still shows the same page.
# qutebrowser reads config.py before it has loaded its page class, and drops
# what config.py imported, so the page class is wrapped when the first window
# is made (or at once, on :config-source). Written without the two sequences a
# Nix '' string treats specially, so nothing here is escaped.
{ ... }:

''
# Matrix autofill (modules/home-manager/apps/qutebrowser/autofill-hook.nix):
# opens the vault's menus when matrix-autofill.user.js asks for one.
def _matrix_autofill():
    import json
    import os
    import secrets
    import sys
    import time
    import weakref
    from qutebrowser.commands import runners
    from qutebrowser.qt.core import QTimer
    from qutebrowser.mainwindow import mainwindow
    from qutebrowser.misc import objects
    from qutebrowser.utils import log, objreg

    prefix = "matrix-autofill:"
    kinds = ("login", "signup", "code", "card", "passkey", "save")
    last = {}
    waiting = {}

    def folder():
        path = os.path.join(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}", "matrix-bitwarden")
        os.makedirs(path, mode=0o700, exist_ok=True)
        return path

    def menu_open():
        """Whether matrix-bitwarden shows a menu now: its lock names a running process."""
        try:
            with open(os.path.join(folder(), "menu.lock")) as f:
                os.kill(int(f.read().strip()), 0)
            return True
        except (OSError, ValueError):
            return False

    def tab_of(page):
        """(window id, tab, whether it is the tab shown in its window) of a page."""
        for win_id in list(objreg.window_registry):
            browser = objreg.get("tabbed-browser", scope="window", window=win_id)
            for tab in browser.widgets():
                if tab._widget.page() is page:
                    return win_id, tab, browser.widget.currentWidget() is tab
        return None, None, False

    def focused(win_id):
        """Whether this qutebrowser window is the focused window."""
        try:
            return objreg.get("main-window", scope="window", window=win_id).isActiveWindow()
        except Exception:
            return False

    def handle(page, text):
        data = json.loads(text)
        kind = data.get("kind")
        if kind not in kinds:
            return
        win_id, tab, shown = tab_of(page)
        # A menu open is a window of its own: what a page asks meanwhile is
        # dropped, not kept for when the menu closes.
        if tab is None or not shown or menu_open():
            return
        waiting.clear()
        if not focused(win_id):
            waiting.update(win=win_id, tab=weakref.ref(tab), url=tab.url().toString(), kind=kind, data=data)
            if not getattr(objects, "matrix_autofill_focus", False):
                objects.qapp.focusWindowChanged.connect(lambda *_: QTimer.singleShot(300, back))
                objects.matrix_autofill_focus = True
            return
        run(win_id, tab, kind, data)

    def back():
        """Back in a window: open the menu that waited for it, if still wanted."""
        if not waiting or not focused(waiting["win"]):
            return
        request = dict(waiting)
        waiting.clear()
        tab = request["tab"]()
        if tab is None:
            return
        win_id, same, shown = tab_of(tab._widget.page())
        if same is tab and shown and tab.url().toString() == request["url"]:
            run(win_id, tab, request["kind"], request["data"])

    def run(win_id, tab, kind, data):
        now = time.monotonic()
        if now - last.get(kind, 0) < 2 or menu_open():
            return
        last[kind] = now
        what = kind
        if kind == "save":
            password = str(data.get("password") or "")[:1024]
            if not password:
                return
            name = secrets.token_hex(8)
            out = os.open(os.path.join(folder(), name + ".save"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(out, "w") as f:
                json.dump({"url": tab.url().toString(), "user": str(data.get("user") or "")[:512],
                           "password": password, "signup": bool(data.get("signup"))}, f)
            what = "save " + name
        runners.CommandRunner(win_id).run_safely("spawn --userscript matrix-bitwarden auto-" + what)

    def wrap_pages():
        if getattr(objects, "matrix_autofill_pages", False):
            return
        from qutebrowser.browser.webengine import webview
        original = webview.WebEnginePage.javaScriptConsoleMessage

        def console_message(self, level, msg, line, source):
            if isinstance(msg, str) and msg.startswith(prefix):
                try:
                    handle(self, msg[len(prefix):])
                except Exception:
                    log.misc.exception("matrix autofill: a page's request failed")
                return None
            return original(self, level, msg, line, source)

        webview.WebEnginePage.javaScriptConsoleMessage = console_message
        objects.matrix_autofill_pages = True

    if "qutebrowser.browser.webengine.webview" in sys.modules:
        wrap_pages()
    elif not getattr(objects, "matrix_autofill_waiting", False):
        original_init = mainwindow.MainWindow.__init__

        def init(self, *args, **kwargs):
            wrap_pages()
            original_init(self, *args, **kwargs)

        mainwindow.MainWindow.__init__ = init
        objects.matrix_autofill_waiting = True


_matrix_autofill()
''
