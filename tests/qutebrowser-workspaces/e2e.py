"""End-to-end test of the workspaces in a real, hidden qutebrowser.

How it works:
  1. Starts a small web server here (pages with titles; /set sets a cookie,
     /get answers whether the request had it) and writes a config.py that
     loads the plugin from this repo plus a test-only :ws-test-dump command.
  2. Runs qutebrowser offscreen on its own data folder, driven by :commands
     on a timer (:later), dumping what it did at each step into JSON files.
  3. Runs it again on the same folder: everything must come back, with only
     the selected tab loaded, and a made-up Zen profile must import.
  4. Before those, on a folder of its own: a qutebrowser session that was
     there before the workspaces is taken into the first space, and a
     :config-source (home-manager runs one on every switch) changes nothing.
     After them: a qutebrowser already running without the workspaces gets
     them by a :config-source (the first switch), taking its open tabs; and
     the container picker (containers-script.nix, built from Nix as the
     module builds it, with a stand-in picker) opens a new tab in the
     container picked, reopens one, and sets a space's container.
     Last, each on a folder of its own: moving through the shown tabs that
     are awake (:ws-tab-next/-prev, Alt+j/k), the tabs used last
     (:ws-tab-recent, Ctrl+Tab), the Essentials (:ws-essential, Alt+<n>)
     and the sidebar's marked row (:ws-cursor-*, Ctrl+Alt+j/k and Enter);
     the look and the mouse; closing tabs (the next awake one shows, never
     a sleeping one; with none awake, the space's empty page, also after a
     restart).
  5. Checks the dumps and the server's log; prints each check, exits 1 when
     one failed. qutebrowser's log is kept when something fails.

Run it outside Claude's sandbox (qutebrowser needs its IPC socket):
    python3 tests/qutebrowser-workspaces/e2e.py [--keep] [--navigation | --look | --closing | --sync]
(--navigation, --look, --closing, --sync: only that part, in under a minute;
the sync part needs the cryptography package, as the helper does.)
It needs qutebrowser on PATH and takes about a minute.
"""

import glob
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
PLUGIN = os.path.abspath(os.path.join(
    HERE, "..", "..", "modules", "home-manager", "apps", "qutebrowser",
    "workspaces", "plugin"))
sys.path.insert(0, HERE)

from test_zen import CONTAINERS, mozlz4, zen_data  # noqa: E402

REQUESTS = []


class Pages(http.server.BaseHTTPRequestHandler):

    def do_GET(self):  # noqa: N802 - the http.server name
        cookie = self.headers.get("Cookie") or ""
        REQUESTS.append((self.path, cookie))
        name = self.path.strip("/").replace("/", "-") or "root"
        body = (f"<title>{name}</title><body>{name} cookie=[{cookie}]</body>"
                ).encode()
        self.send_response(200)
        if self.path.startswith("/set"):
            self.send_header("Set-Cookie", "ws=1; Max-Age=3600; Path=/")
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


CONFIG = r'''
config.load_autoconfig(False)
import sys, os, json
sys.path.insert(0, {pkgdir!r})
import workspaces
workspaces.setup(c, config, width=240)
c.url.default_page = "about:blank"
c.url.start_pages = ["about:blank"]
c.tabs.background = False

from qutebrowser.api import cmdutils
from qutebrowser.misc import objects as _objects
from qutebrowser.qt.core import QPoint as _QPoint
from qutebrowser.qt.widgets import QAbstractItemView as _QAbstractItemView
# Imported now: qutebrowser drops what config.py imported once it has run.
from workspaces import sidebar as _sb

def ws_test_dump(label: str, win_id: int) -> None:
    """Write what the workspaces look like now (tests only)."""
    from qutebrowser.misc import objects
    app = getattr(objects, "_matrix_workspaces").hooks
    man = app.manager
    out = {{"label": label}}
    if man is None:
        out["attached"] = False
    else:
        man.save_now(wait=True)
        man.host.bar.flush()
        store = man.store
        tb = man.tb
        out["attached"] = True
        out["spaces"] = [s.name for s in store.spaces]
        out["active"] = store.active_space.name
        out["widget"] = []
        empty = man.empty_tab()
        for tab in tb.widgets():
            if tab is empty:
                continue
            tid = man.id_of(tab)
            rec = store.tabs.get(tid)
            out["widget"].append({{
                "id": tid, "title": man.title(tid) if rec else None,
                "url": man.url(tid) if rec else None,
                "state": man.state(tid) if rec else None,
                "pinned": bool(rec and rec.pinned), "essential": bool(rec and rec.essential),
                "container": app.profiles.container_of(tab._widget.page().profile()),
                "qb_pinned": tab.data.pinned,
                "loading": man.loading(tid) if rec else None,
                "changed_from_pin": man.changed_from_pin(tid) if rec else None}})
        cur = man.current_id()
        out["current"] = man.title(cur) if cur else None
        # The space's empty page (no tab selected).
        out["empty"] = man.empty_shown()
        out["empty_at"] = tb.widget.indexOf(empty) if empty is not None else None
        out["empty_url"] = empty.url().toString() if empty is not None else None
        out["empty_pid"] = (empty._widget.page().renderProcessPid()
                            if empty is not None else None)
        out["empty_pane"] = bool(empty is not None and [
            w for w in empty.findChildren(_sb.EmptyPage) if w.isVisible()])
        out["url_text"] = man.host.bar.top.url.shown_text()
        if man.sync is not None:
            s = man.sync
            out["sync"] = {{"signedIn": s.signed_in, "email": s.email,
                           "joined": s.state.joined, "status": s.status,
                           "error": s.error, "held": sorted(s.state.held),
                           "describe": s.describe()}}
        out["objects"] = len(man.objs)
        out["busy"] = man._busy
        out["pending"] = len(man.pending)
        tree = man.host.bar.tree
        rows = []
        def walk(item, depth):
            for i in range(item.childCount()):
                child = item.child(i)
                rows.append([depth, child.text(0), child.data(0, 0x0100 + 2), child.isHidden()])
                walk(child, depth + 1)
        walk(tree.invisibleRootItem(), 0)
        out["tree"] = rows
        key = tree.cursor
        if key in store.tabs:
            key = man.title(key)
        elif key in store.folders:
            key = "folder " + store.folders[key].name
        out["cursor"] = key
        out["essentials_grid"] = len(man.host.bar.essentials.items)
        out["spacebar"] = man.host.bar.spaces.layout_.count()
        out["icons"] = [s.icon for s in store.spaces]
        out["folder_names"] = sorted(f.name for f in store.folders.values())
        out["windows"] = []
        from qutebrowser.utils import objreg
        for w in objreg.window_registry.values():
            out["windows"].append({{"private": w.is_private,
                                   "urls": [t.url().toString() for t in w.tabbed_browser.widgets()]}})
        out["sidebar_shown"] = man.host.shown()
        out["header_dot"] = man.host.bar.header.dot
        out["temp_profiles"] = sorted(c for c in app.profiles.ids() if c < 0)
        out["store"] = store.to_json()
        out["file"] = man.app.file.path
        out["store"].pop("lastCollected", None)
    pid = os.getpid()
    def ancestor(p):
        try:
            for _ in range(6):
                with open(f"/proc/{{p}}/stat") as f:
                    p = int(f.read().rsplit(")", 1)[1].split()[1])
                if p == pid:
                    return True
        except OSError:
            pass
        return False
    renderers = 0
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                with open(f"/proc/{{p}}/cmdline", "rb") as f:
                    cmd = f.read()
            except OSError:
                continue
            if b"QtWebEngineProcess" in cmd and b"--type=renderer" in cmd and ancestor(int(p)):
                renderers += 1
    out["renderers"] = renderers
    with open(os.path.join({outdir!r}, label + ".json"), "w") as f:
        json.dump(out, f, indent=1, default=str)

def ws_test_ui(win_id: int) -> None:
    """Use the sidebar the way the mouse does (tests only)."""
    QPoint, QAbstractItemView, sb = _QPoint, _QAbstractItemView, _sb
    man = getattr(_objects, "_matrix_workspaces").hooks.manager
    bar = man.host.bar
    res = {{}}
    shown = []
    keep = sb.Menus._show
    sb.Menus._show = lambda self, menu, at: shown.append(menu)
    try:
        menus = sb.Menus(bar)
        store = man.store
        for tid in list(store.space_tabs(store.active)) + list(store.essentials):
            menus.tab(tid, QPoint())
        for fid in list(store.folders):
            menus.folder(fid, QPoint())
        menus.separator(QPoint())
        menus.background(QPoint())
        for space in store.spaces:
            menus.space(space.uuid, at=bar.header)
        res["menus"] = len(shown)
        res["menu_texts"] = sorted({{a.text() for m in shown for a in m.actions() if a.text()}})
        # The space menu's "Rename…" asks in qutebrowser's prompt.
        space_menu = shown[-1]
        rename = [a for a in space_menu.actions() if a.text() == "Rename…"][0]
        rename.trigger()
    finally:
        sb.Menus._show = keep
    tree = bar.tree
    tabs = [i for i in tree.items.values() if i.data(0, sb.KIND_ROLE) == "tab"]
    target = tabs[-1].data(0, sb.ID_ROLE)
    tree._clicked(tabs[-1], 0)
    res["clicked"] = man.current_id() == target
    bar.rebuild()
    folders = [i for i in tree.items.values() if i.data(0, sb.KIND_ROLE) == "folder"]
    if not folders:
        man.new_folder("UI")
        bar.rebuild()
        folders = [i for i in tree.items.values() if i.data(0, sb.KIND_ROLE) == "folder"]
    fid = folders[0].data(0, sb.ID_ROLE)
    was = man.store.folders[fid].collapsed
    tree._clicked(folders[0], 0)
    res["folder_toggled"] = man.store.folders[fid].collapsed != was
    bar.rebuild()
    tree._clicked(tree.items[fid], 0)
    bar.rebuild()
    pos = QAbstractItemView.DropIndicatorPosition
    normal = man.store.active_space.normal[-1]
    where, kw = tree._drop_place(tree.items[fid], pos.OnItem, normal)
    man.move_item(normal, where, **kw)
    res["dropped_into_folder"] = man.store.tabs[normal].folder == fid
    where, kw = tree._drop_place(None, pos.OnViewport, normal)
    man.move_item(normal, where, **kw)
    res["dropped_back_to_normal"] = not man.store.tabs[normal].pinned
    man.move_item(normal, sb.model.ESSENTIALS)
    res["dropped_into_essentials"] = normal in man.store.essentials
    man.move_item(normal, sb.model.normal_of(man.store.active), index=0)
    bar.rebuild()
    bar.spaces.buttons[0].click()
    res["space_button"] = man.store.active == man.store.spaces[0].uuid
    with open(os.path.join({outdir!r}, "ui.json"), "w") as f:
        json.dump(res, f, indent=1)

def ws_test_look(label: str) -> None:
    """The sidebar's look and the mouse's ways, used and written down (tests
    only): the status bar, the page's frame, the address, the colors, a
    swipe, the tilt wheel, Ctrl+wheel, the mouse's side buttons, the
    pinned tabs' chevron, a row's x button."""
    from qutebrowser.config import config as qbconfig
    from qutebrowser.qt.core import QPoint, QPointF, QEvent, Qt
    from qutebrowser.qt.gui import QWheelEvent, QMouseEvent, QHoverEvent
    from qutebrowser.qt.widgets import QApplication
    man = getattr(_objects, "_matrix_workspaces").hooks.manager
    bar = man.host.bar
    man.flush()
    bar.flush()
    store = man.store
    out = {{"label": label}}
    def state():
        m = bar.host.frame.layout_.contentsMargins()
        return {{
            "active": store.active_space.name,
            "widgets": list(qbconfig.val.statusbar.widgets),
            "status_trimmed": [man.win.status.url.isHidden(),
                               man.win.status.tabindex.isHidden(),
                               not man.win.status.backforward.enabled,
                               not man.win.status.prog.enabled],
            "others_url_hidden": [w.status.url.isHidden()
                                  for w in __import__("qutebrowser.utils.objreg",
                                                      fromlist=["x"]).window_registry.values()
                                  if w is not man.win],
            "status_bg": qbconfig.val.colors.statusbar.normal.bg,
            "base": bar.look.base.name(),
            "margins": [m.left(), m.top(), m.right(), m.bottom()],
            "handle": bar.host.handleWidth(),
            "corners": sum(1 for c in bar.host.frame.corners if c.isVisible()),
            "url_text": bar.top.url.shown_text(),
            "current_url": man.url(man.current_id()) if man.current_id() else None,
            "theme": store.active_space.theme,
            "dark": bar.look.dark,
            "collapsed_pins": store.active_space.collapsed_pins,
            "hidden_rows": [bar.tree.items[t].text(0) for t in bar.tree.items
                            if bar.tree.items[t].isHidden()],
            "zen_icon": _sb.space_pixmap(store.active_space, bar.look.text, 16, 1.0) is not None,
            "overlays": sum(1 for w in bar.findChildren(_QWidget)
                            if isinstance(w, (_QLabel, _sb.BackgroundCover))
                            and w.isVisible()),
            "overlay_kinds": [[type(w).__name__, w.geometry().getRect(),
                               bar._slide is not None and w is bar._slide.label,
                               bar._swipe is not None and w in bar._swipe,
                               bar._slide._clock.elapsed() if bar._slide is not None else None,
                               bar._slide._timer is not None and bar._slide._timer.isActive()
                               if bar._slide is not None else None]
                              for w in bar.findChildren(_QWidget)
                              if isinstance(w, (_QLabel, _sb.BackgroundCover))
                              and w.isVisible()],
        }}
    out["before"] = state()
    if label != "look-start":   # the mouse's ways once, in the first call
        with open(os.path.join({outdir!r}, label + ".json"), "w") as f:
            json.dump(out, f, indent=1, default=str)
        return
    vp = bar.tree.viewport()
    pos = QPointF(20, 20)
    gpos = QPointF(vp.mapToGlobal(QPoint(20, 20)))
    shift = [0]
    def wheel(pixel, angle, phase, mods=Qt.KeyboardModifier.NoModifier):
        # Each event its own (as a real device's have their own times; PyQt
        # can't set one here, so the place moves by a pixel).
        shift[0] += 1
        event = QWheelEvent(pos, gpos + QPointF(shift[0], 0), pixel, angle,
                            Qt.MouseButton.NoButton, mods, phase, False)
        QApplication.sendEvent(vp, event)
    names = lambda: store.active_space.name
    order = [s.name for s in store.spaces]
    out["order"] = order
    # A swipe to the left (scrolling right): the next space.
    wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollBegin)
    for _ in range(8):
        wheel(QPoint(-30, 0), QPoint(-90, 0), Qt.ScrollPhase.ScrollUpdate)
    wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollEnd)
    bar.flush()
    out["after_swipe"] = names()
    # A short swipe stays.
    wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollBegin)
    wheel(QPoint(-20, 0), QPoint(-60, 0), Qt.ScrollPhase.ScrollUpdate)
    wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollEnd)
    bar.flush()
    out["after_short_swipe"] = names()
    # Up and down on the touchpad scroll the tabs: no space change.
    wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollBegin)
    for _ in range(5):
        wheel(QPoint(2, -30), QPoint(6, -90), Qt.ScrollPhase.ScrollUpdate)
    wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollEnd)
    bar.flush()
    out["after_vertical"] = names()
    # The tilt wheel's notch to the left: the previous space.
    bar.gestures._last = 0
    wheel(QPoint(0, 0), QPoint(120, 0), Qt.ScrollPhase.NoScrollPhase)
    bar.flush()
    out["after_tilt"] = names()
    # Ctrl+wheel down: the next space; up again: back.
    bar.gestures._last = 0
    wheel(QPoint(0, 0), QPoint(0, -120), Qt.ScrollPhase.NoScrollPhase,
          Qt.KeyboardModifier.ControlModifier)
    bar.flush()
    out["after_ctrl_wheel"] = names()
    bar.gestures._last = 0
    wheel(QPoint(0, 0), QPoint(0, 120), Qt.ScrollPhase.NoScrollPhase,
          Qt.KeyboardModifier.ControlModifier)
    bar.flush()
    # The mouse's back button over the sidebar: the previous space.
    QApplication.sendEvent(vp, QMouseEvent(QEvent.Type.MouseButtonPress, pos, gpos,
                           Qt.MouseButton.BackButton, Qt.MouseButton.BackButton,
                           Qt.KeyboardModifier.NoModifier))
    bar.flush()
    out["after_back_button"] = names()
    QApplication.sendEvent(vp, QMouseEvent(QEvent.Type.MouseButtonPress, pos, gpos,
                           Qt.MouseButton.ForwardButton, Qt.MouseButton.ForwardButton,
                           Qt.KeyboardModifier.NoModifier))
    bar.flush()
    out["after_forward_button"] = names()
    import time as _time
    def swipe(begin=True, end=True, steps=8):
        if begin:
            wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollBegin)
        for _ in range(steps):
            wheel(QPoint(-30, 0), QPoint(-90, 0), Qt.ScrollPhase.ScrollUpdate)
        if end:
            wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollEnd)
        bar.flush()
    # Systems that send no ScrollBegin: two swipes, a pause between.
    trace = []
    real_wheel = bar.gestures._wheel
    def traced(event):
        before = bar.gestures._mode
        answer = real_wheel(event)
        trace.append([str(event.phase()).split(".")[-1], event.pixelDelta().x(),
                      before, bar.gestures._mode, answer, bar._swipe is not None])
        return answer
    bar.gestures._wheel = traced
    seen = [names()]
    swipe(begin=False)
    seen.append(names())
    _time.sleep(0.35)
    swipe(begin=False)
    seen.append(names())
    out["no_begin"] = seen
    out["no_begin_trace"] = trace
    bar.gestures._wheel = real_wheel
    # A new gesture beginning before the swipe ended: that swipe ends first.
    _time.sleep(0.35)
    before = names()
    swipe(end=False, steps=4)
    wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollBegin)
    wheel(QPoint(0, 0), QPoint(0, 0), Qt.ScrollPhase.ScrollEnd)
    bar.flush()
    out["restarted"] = [before, names(), bar._swipe is None]
    # Quick switches, one over the other's slide.
    for _ in range(3):
        bar.switch_by(1)
        bar.flush()
    # The chevron on the space's icon hides the pinned tabs (in Space, which
    # has one).
    man.switch(store.spaces[0].uuid)
    bar.flush()
    header = bar.header
    click = QPointF(header._icon_rect().center())
    for kind in (QEvent.Type.MouseButtonPress, QEvent.Type.MouseButtonRelease):
        QApplication.sendEvent(header, QMouseEvent(kind, click,
                               QPointF(header.mapToGlobal(click.toPoint())),
                               Qt.MouseButton.LeftButton, Qt.MouseButton.LeftButton,
                               Qt.KeyboardModifier.NoModifier))
    bar.flush()
    out["after_chevron"] = state()
    man.toggle_pins()
    bar.flush()
    # A row's x closes its tab: hover it, press and release on the x.
    tree = bar.tree
    rows = [i for i in tree.items.values()
            if i.data(0, _sb.KIND_ROLE) == "tab" and not i.isHidden()
            and i.data(0, _sb.ID_ROLE) in store.tabs
            and not store.tabs[i.data(0, _sb.ID_ROLE)].pinned]
    item = rows[-1]
    victim = item.data(0, _sb.ID_ROLE)
    rect = tree.visualItemRect(item)
    spot = QPointF(rect.right() - 2 - 6 - 12, rect.center().y())
    gspot = QPointF(vp.mapToGlobal(spot.toPoint()))
    QApplication.sendEvent(vp, QHoverEvent(QEvent.Type.HoverEnter, spot, gspot, QPointF(-1, -1)))
    QApplication.sendEvent(vp, QMouseEvent(QEvent.Type.MouseMove, spot, gspot,
                           Qt.MouseButton.NoButton, Qt.MouseButton.NoButton,
                           Qt.KeyboardModifier.NoModifier))
    out["button_under_mouse"] = tree._button_at(item, spot.toPoint())
    for kind in (QEvent.Type.MouseButtonPress, QEvent.Type.MouseButtonRelease):
        QApplication.sendEvent(vp, QMouseEvent(kind, spot, gspot,
                               Qt.MouseButton.LeftButton, Qt.MouseButton.LeftButton,
                               Qt.KeyboardModifier.NoModifier))
    bar.flush()
    out["closed_by_x"] = victim not in store.tabs
    out["after"] = state()
    with open(os.path.join({outdir!r}, label + ".json"), "w") as f:
        json.dump(out, f, indent=1, default=str)

def ws_test_pick(text: str) -> None:
    """What the stand-in picker picks next (tests only)."""
    with open({pickfile!r}, "w") as f:
        f.write(text)

# :config-source runs this file again; the commands are there already then.
if "ws-test-pick" not in _objects.commands:
    cmdutils.register(name="ws-test-pick", maxsplit=0)(ws_test_pick)
from qutebrowser.qt.widgets import QWidget as _QWidget, QLabel as _QLabel
if "ws-test-look" not in _objects.commands:
    cmdutils.register(name="ws-test-look")(ws_test_look)
if "ws-test-ui" not in _objects.commands:
    cmdutils.register(name="ws-test-ui")(
        cmdutils.argument("win_id", value=cmdutils.Value.win_id)(ws_test_ui))
if "ws-test-dump" not in _objects.commands:
    cmdutils.register(name="ws-test-dump")(
        cmdutils.argument("win_id", value=cmdutils.Value.win_id)(ws_test_dump))

def ws_test_ctrl_up() -> None:
    """Let go of Ctrl (tests only): a real key release of Control, as the
    keyboard sends it (fake-key can't send Ctrl alone)."""
    from qutebrowser.qt.core import QEvent, Qt
    from qutebrowser.qt.gui import QKeyEvent
    from qutebrowser.qt.widgets import QApplication
    target = QApplication.focusWidget() or QApplication.activeWindow()
    QApplication.sendEvent(target, QKeyEvent(QEvent.Type.KeyRelease, Qt.Key.Key_Control,
                                             Qt.KeyboardModifier.NoModifier))

if "ws-test-ctrl-up" not in _objects.commands:
    cmdutils.register(name="ws-test-ctrl-up")(ws_test_ctrl_up)
'''


# A session qutebrowser saved before the workspaces were there.
OLD_SESSION = """windows:
- active: true
  geometry: null
  tabs:
  - history:
    - url: {base}/page/old1
      title: old1
      active: true
  - active: true
    history:
    - url: {base}/page/old2
      title: old2
      active: true
"""


# A config.py without the workspaces until :ws-test-flag; then (after a
# :config-source) it runs the test config.py, as a home-manager switch would.
LIVE_CONFIG = r'''
config.load_autoconfig(False)
import os
from qutebrowser.api import cmdutils
from qutebrowser.misc import objects as _objects
c.url.default_page = "about:blank"
c.url.start_pages = ["about:blank"]

def ws_test_flag() -> None:
    """Turn the workspaces on at the next :config-source (tests only)."""
    open({flag!r}, "w").close()

if "ws-test-flag" not in _objects.commands:
    cmdutils.register(name="ws-test-flag")(ws_test_flag)
if os.path.exists({flag!r}):
    with open({main!r}) as _f:
        exec(_f.read())
'''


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


def container_picker(work, folder):
    """matrix-containers as the module builds it, with a stand-in picker.

    The stand-in prints the number of the first line holding what
    :ws-test-pick wrote. None when nix-instantiate or jq is missing.
    """
    nix = shutil.which("nix-instantiate")
    jq = shutil.which("jq") or next(iter(sorted(glob.glob(
        "/nix/store/*-jq-*-bin/bin/jq"))), None)
    if nix is None or jq is None:
        return None
    source = os.path.join(PLUGIN, "..", "containers-script.nix")
    text = json.loads(subprocess.run(
        [nix, "--eval", "--strict", "--json", "-E",
         f"import {os.path.abspath(source)} {{ }}"],
        check=True, capture_output=True, text=True).stdout)
    picker = os.path.join(work, "stand-in-picker")
    with open(picker, "w") as f:
        f.write(STAND_IN_PICKER.format(pickfile=os.path.join(work, "pick.txt")))
    os.chmod(picker, 0o755)
    os.makedirs(folder, exist_ok=True)
    path = os.path.join(folder, "matrix-containers")
    with open(path, "w") as f:
        f.write("#!/usr/bin/env bash\nset -o errexit\nset -o nounset\n"
                "set -o pipefail\n"
                f"export PATH={os.path.dirname(jq)}:$PATH\n"
                f"PICKER={picker}\n" + text)
    os.chmod(path, 0o755)
    return path


STAND_IN_PICKER = r'''#!/usr/bin/env bash
# The stand-in for matrix-picker: the first line holding the picked text.
want=$(cat {pickfile!r} 2>/dev/null || true)
i=0
while IFS= read -r line; do
    if [[ $line == *"$want"* ]]; then
        echo "$i"
        exit 0
    fi
    i=$((i + 1))
done
exit 1
'''


def run_qutebrowser(work, basedir, commands, label, seconds,
                    config="config.py"):
    args = ["qutebrowser", "--basedir", basedir, "--no-err-windows",
            "--config-py", os.path.join(work, config),
            "-s", "qt.chromium.sandboxing", "disable-all",
            "-s", "content.notifications.enabled", "false"]
    t = 0
    for delay, cmd in commands:
        t += delay
        args.append(f":later {t} {cmd}")
    args.append(f":later {t + 1500} quit")
    env = dict(os.environ, QT_QPA_PLATFORM="offscreen")
    env.pop("LD_LIBRARY_PATH", None)
    log = os.path.join(work, f"{label}.log")
    with open(log, "w") as f:
        proc = subprocess.run(args, stdout=f, stderr=subprocess.STDOUT,
                              env=env, timeout=seconds, check=False)
    return proc.returncode, log


def load(outdir, label):
    try:
        with open(os.path.join(outdir, label + ".json")) as f:
            return json.load(f)
    except OSError:
        return None


def errors_in(log):
    bad = []
    with open(log, errors="replace") as f:
        for line in f:
            if ("Traceback" in line or "Uncaught exception" in line
                    or "workspaces:" in line or "ERROR: " in line
                    and "chromium" not in line.lower()
                    and "skia" not in line.lower()):
                bad.append(line.rstrip())
    return bad


def look(work, base, outdir, check):
    """Zen's look: colors in Zen's layout, the status bar and the page's
    frame, the address, and the mouse's and touchpad's ways."""
    print("Look: Zen's colors, the window around the page, the mouse and the touchpad")
    steps = [
        (2500, f"open {base}/page/l1"),
        (900, "ws-new Two ;; ws-new Three ;; ws-switch Space"),
        (700, f"open -t {base}/page/pinned"),
        (800, "ws-tab-pin"),
        (700, f"open -t {base}/page/l2"),
        (800, f"open -t {base}/page/l3"),
        (1500, "ws-test-look look-start"),
        # The step above takes over a second (its pauses): time to settle.
        (3500, "ws-test-look look-settled"),
        (300, "ws-color 8"),
        (300, "ws-test-dump look-color"),
        (300, "ws-color --opacity 0.7"),
        (300, "ws-test-dump look-opacity"),
        (300, "ws-color 2 6 9"),
        (300, "ws-test-dump look-three"),
        (300, "ws-color #336699 --exact"),
        (300, "ws-test-dump look-exact"),
        (300, "ws-color 9 --harmony analogous --opacity 0.6"),
        (300, "ws-test-dump look-harmony"),
        (300, "ws-color none"),
        (300, "ws-test-dump look-none"),
        (300, f"open -p {base}/page/private"),
        (900, "ws-color 2 --opacity 0.8"),
        (300, "ws-icon chrome://browser/skin/zen-icons/selectable/skull.svg"),
        (500, "ws-test-look look-used"),
        (300, "ws-sidebar hide"),
        (400, "ws-test-look look-hidden"),
        (300, "ws-sidebar show"),
    ]
    code, log = run_qutebrowser(work, os.path.join(work, "qb-look"), steps, "look", 60)
    check(code == 0, "qutebrowser ran and quit (look)", f"exit {code}")
    d = load(outdir, "look-start") or {}
    b = d.get("before", {})
    check(b and b["status_trimmed"] == [True, True, True, True]
          and "url" in b["widgets"] and b["status_bg"] == b["base"],
          "the sidebar's window's status bar loses the address, back/forward, "
          "tab number and loading bar (the setting stays) and takes the "
          "space's colors",
          str(b and (b["status_trimmed"], b["widgets"], b["status_bg"], b["base"])))
    check(b and b["margins"] == [0, 8, 8, 8] and b["handle"] == 5
          and b["corners"] == 4,
          "the page sits inset as in Zen (8px; 5px from the sidebar), with "
          "rounded corners", str(b and (b["margins"], b["handle"], b["corners"])))
    check(b.get("url_text", "").startswith("http://127.0.0.1:")
          and "/page" not in b.get("url_text", ""),
          "the address field shows the site (other than https: with its scheme)",
          str((b.get("url_text"), b.get("current_url"))))
    order = d.get("order", [])
    check(order[:3] == ["Space", "Two", "Three"]
          and d.get("after_swipe") == "Two"
          and d.get("after_short_swipe") == "Two"
          and d.get("after_vertical") == "Two",
          "a sideways swipe over the sidebar shows the next space; a short "
          "one stays, and so does scrolling up and down",
          str((order, d.get("after_swipe"), d.get("after_short_swipe"),
               d.get("after_vertical"))))
    check(d.get("after_tilt") == "Space" and d.get("after_ctrl_wheel") == "Two",
          "the tilt wheel and Ctrl+wheel show the space beside",
          str((d.get("after_tilt"), d.get("after_ctrl_wheel"))))
    check(d.get("after_back_button") == "Three"
          and d.get("after_forward_button") == "Space",
          "the mouse's back/forward buttons over the sidebar show the "
          "previous/next space (round the ends)",
          str((d.get("after_back_button"), d.get("after_forward_button"))))
    nxt = lambda name: order[(order.index(name) + 1) % len(order)] \
        if name in order else None
    seen = d.get("no_begin", [None, None, None])
    check(seen[1] == nxt(seen[0]) and seen[2] == nxt(seen[1]),
          "swipes work where the system sends no gesture start, one after "
          "another", str(seen))
    restarted = d.get("restarted", [None, None, False])
    check(restarted[1] == nxt(restarted[0]) and restarted[2] is True,
          "a gesture starting before a swipe ended ends that swipe first "
          "(once)", str(restarted))
    settled = (load(outdir, "look-settled") or {}).get("before", {})
    check(settled and settled.get("overlays") == 0,
          "no picture of the sidebar is left over after swipes and quick "
          "switches", str(settled and settled.get("overlays")))
    chev = d.get("after_chevron", {})
    check(chev.get("collapsed_pins") is True
          and "page-pinned" in chev.get("hidden_rows", []),
          "the chevron on the space's icon hides its pinned tabs",
          str((chev.get("collapsed_pins"), chev.get("hidden_rows"))))
    check(d.get("button_under_mouse") == "close" and d.get("closed_by_x"),
          "a row's x (on hover) closes its tab",
          str((d.get("button_under_mouse"), d.get("closed_by_x"))))

    def theme_of(label):
        dd = load(outdir, label) or {}
        spaces = dd.get("store", {}).get("spaces", [])
        mine = [x for x in spaces if x["name"] == dd.get("active")]
        return mine[0].get("theme") if mine else None
    t = theme_of("look-color") or {}
    cols = t.get("gradientColors", [])
    check(t.get("type") == "gradient" and len(cols) == 1
          and cols[0]["c"] == [108, 186, 217] and cols[0]["isPrimary"]
          and cols[0]["lightness"] == 85 and cols[0]["type"] == "explicit-lightness"
          and t.get("opacity") == 0.5 and t.get("texture") == 0,
          ":ws-color sets the space's theme in Zen's layout (ready for its sync)",
          str(t))
    t = theme_of("look-opacity") or {}
    check(t.get("opacity") == 0.7 and [c["c"] for c in t.get("gradientColors", [])]
          == [[108, 186, 217]], ":ws-color --opacity keeps the colors", str(t))
    t = theme_of("look-three") or {}
    check([c["c"] for c in t.get("gradientColors", [])]
          == [[242, 155, 187], [248, 213, 88], [102, 103, 137]]
          and [c["isPrimary"] for c in t["gradientColors"]] == [True, False, False],
          ":ws-color with three colors makes Zen's three-color gradient", str(t))
    t = theme_of("look-exact") or {}
    cols = t.get("gradientColors", [])
    check(cols and cols[0]["c"] == "#336699" and cols[0]["isCustom"],
          ":ws-color --exact (after the colors too) keeps a custom color", str(t))
    t = theme_of("look-harmony") or {}
    check(len(t.get("gradientColors", [])) == 3 and t.get("opacity") == 0.6
          and t["gradientColors"][0]["algorithm"] == "analogous",
          ":ws-color --harmony adds the harmony's colors", str(t))
    t = theme_of("look-none") or {}
    check(t.get("gradientColors") == [] and t.get("type") == "gradient",
          ":ws-color none: no color", str(t))
    used = (load(outdir, "look-used") or {}).get("before", {})
    check(used and used.get("dark") is False and used.get("zen_icon")
          and used["status_bg"] == used["base"],
          "a light color gets dark text; Zen's space icons show",
          str(used and (used.get("dark"), used.get("zen_icon"))))
    check(used and used.get("others_url_hidden") == [False],
          "another window (a private one) keeps its status bar's address",
          str(used and used.get("others_url_hidden")))
    hidden = (load(outdir, "look-hidden") or {}).get("before", {})
    check(hidden and hidden["status_trimmed"][:2] == [False, False]
          and hidden["margins"] == [8, 8, 8, 8],
          "with the sidebar hidden, the status bar has its address back and "
          "the page its margin all round",
          str(hidden and (hidden["widgets"], hidden["margins"])))
    bad = errors_in(log)
    check(not bad, "no errors in qutebrowser's log (look)", "\n        ".join(bad[:8]))


def navigation(work, base, outdir, check):
    """Alt+j/k, Ctrl+Tab, Alt+<n> and the sidebar's cursor (Ctrl+Alt+j/k, Enter)."""
    print("Navigation: the shown tabs, the Essentials and the sidebar's cursor")
    steps = [
        (2500, "ws-test-dump n-start"),
        (300, "open -t about:blank"),
        (300, f"open -t {base}/page/e"),
        (700, "ws-tab-essential"),
        (300, f"open -t {base}/page/p1"),
        (700, "ws-tab-pin"),
        (300, "ws-tab-folder F"),
        (300, f"open -t {base}/page/p2"),
        (700, "ws-tab-pin"),
        (300, f"open -t {base}/page/a"),
        (700, f"open -t {base}/page/b"),
        (700, f"open -t {base}/page/c"),
        (900, "ws-test-dump n-built"),
        (300, "ws-tab-next"),
        (500, "ws-test-dump n-wrap"),
        (300, "ws-tab-prev"),
        (500, "ws-test-dump n-back"),
        (300, "ws-tab-next"),
        (300, "ws-folder-toggle --folder F"),
        (300, "ws-tab-next"),
        (500, "ws-test-dump n-p2"),
        (300, "ws-tab-prev"),
        (500, "ws-test-dump n-skip"),
        (300, "ws-essential 1"),
        (500, "ws-test-dump n-essential"),
        (300, "ws-tab-next"),
        (500, "ws-test-dump n-from-essential"),
        (300, "ws-tab-select page-b"),
        (500, "ws-tab-unload"),
        (500, "ws-tab-select page-a"),
        (500, "ws-test-dump n-sleeping"),
        (300, "ws-tab-next"),
        (900, "ws-test-dump n-skipped"),
        (300, "ws-tab-select page-a"),
        (500, "ws-cursor-next"),
        (400, "ws-test-dump n-cursor"),
        (300, "ws-cursor-prev"),
        (300, "ws-cursor-prev"),
        (300, "ws-cursor-prev"),
        (300, "ws-cursor-prev"),
        (300, "ws-cursor-prev"),
        (400, "ws-test-dump n-cursor-folder"),
        (300, "ws-cursor-open"),
        (700, "ws-test-dump n-folder-open"),
        (300, "ws-cursor-next"),
        (300, "ws-cursor-open"),
        (900, "ws-test-dump n-cursor-opened"),
        # Alt+Shift+K / J: up from the top normal tab into the pinned tabs,
        # and back down.
        (300, "ws-tab-select about:blank ;; tab-close"),
        (500, "ws-tab-select page-a ;; ws-tab-move -"),
        (600, "ws-test-dump n-moved-up"),
        (300, "ws-tab-move +"),
        (600, "ws-test-dump n-moved-down"),
        # Ctrl+Tab: the tabs used last, while Ctrl is held; letting go stays.
        (300, "ws-tab-select page-c"),
        (300, "ws-tab-select page-p2"),
        (300, "ws-tab-select page-a"),     # used last: a, p2, c, … (b asleep)
        (400, "ws-tab-recent"),
        (600, "ws-test-dump n-recent1"),
        (300, "ws-tab-recent"),            # Ctrl still held: one further back
        (600, "ws-test-dump n-recent2"),
        (300, "ws-tab-recent --back"),     # and forward again
        (600, "ws-test-dump n-recent-back"),
        (300, "ws-test-ctrl-up"),          # stays on p2: used last p2, a, c
        (600, "ws-tab-recent"),
        (300, "ws-test-ctrl-up"),
        (600, "ws-test-dump n-recent-kept"),
    ]
    code, log = run_qutebrowser(work, os.path.join(work, "qb-nav"), steps, "nav", 90)
    check(code == 0, "qutebrowser ran and quit (navigation)", f"exit {code}")

    def current(label):
        d = load(outdir, label)
        return d and d.get("current")

    d = load(outdir, "n-built")
    rows = d and [r[1] for r in d["tree"] if r[2] in ("tab", "folder")]
    check(rows and rows[:2] == ["F", "page-p1"] and rows[-3:] == ["page-a", "page-b", "page-c"],
          "the space is built: folder F with p1, then p2, then the normal tabs", str(rows))
    check(current("n-wrap") == "page-p1",
          "Alt+j after the last tab goes round to the first shown one (not the Essential)",
          str(current("n-wrap")))
    check(current("n-back") == "page-c", "Alt+k goes back", str(current("n-back")))
    check(current("n-p2") == "page-p2", "Alt+j from a tab of a closed folder goes on",
          str(current("n-p2")))
    check(current("n-skip") == "page-c",
          "Alt+k skips the pinned tab of the closed folder (round to the last)",
          str(current("n-skip")))
    check(current("n-essential") == "page-e", "Alt+1 goes to the first Essential",
          str(current("n-essential")))
    check(current("n-from-essential") == "page-p2",
          "Alt+j from an Essential goes to the first shown tab", str(current("n-from-essential")))
    d = load(outdir, "n-sleeping")
    b = d and [w for w in d["widget"] if w["title"] == "page-b"]
    check(b and b[0]["state"] != "loaded", "page-b sleeps after :ws-tab-unload",
          str(b and b[0]["state"]))
    d = load(outdir, "n-skipped")
    b = d and [w for w in d["widget"] if w["title"] == "page-b"]
    check(d and d["current"] == "page-c" and b and b[0]["state"] != "loaded",
          "Alt+j skips the sleeping tab, which stays asleep", str(d and (d["current"], b)))
    d = load(outdir, "n-cursor")
    check(d and d["cursor"] == "page-b" and d["current"] == "page-a",
          "Ctrl+Alt+j marks the next row, the selected tab stays",
          str(d and (d["cursor"], d["current"])))
    d = load(outdir, "n-cursor-folder")
    check(d and d["cursor"] == "folder F",
          "Ctrl+Alt+k goes up over the New Tab row and p2 to the closed folder",
          str(d and d["cursor"]))
    d = load(outdir, "n-folder-open")
    p1 = d and [r for r in d["tree"] if r[1] == "page-p1"]
    check(d and p1 and p1[0][3] is False and d["cursor"] == "folder F"
          and d["current"] == "page-a",
          "Ctrl+Alt+Enter on the folder opens it; the mark stays on it",
          str(d and (p1, d["cursor"], d["current"])))
    d = load(outdir, "n-cursor-opened")
    check(d and d["current"] == "page-p1" and d["cursor"] is None,
          "Ctrl+Alt+Enter on a tab selects it and the mark goes",
          str(d and (d["current"], d["cursor"])))
    def place(label):
        w = (load(outdir, label) or {}).get("widget", [])
        at = [i for i, x in enumerate(w) if x["title"] == "page-a"]
        pinned = [i for i, x in enumerate(w) if x["pinned"]]
        return w, (at[0] if at else None), pinned
    w, at, pinned = place("n-moved-up")
    check(at is not None and w[at]["pinned"] and at == max(pinned),
          ":ws-tab-move - on the top normal tab pins it, at the pinned tabs' end",
          str([(x["title"], x["pinned"]) for x in w]))
    def recent(label):
        d = load(outdir, label)
        return d and d.get("current")
    check(recent("n-recent1") == "page-p2", "Ctrl+Tab goes to the tab used before this one",
          str(recent("n-recent1")))
    check(recent("n-recent2") == "page-c", "Ctrl+Tab again, Ctrl held: one further back",
          str(recent("n-recent2")))
    check(recent("n-recent-back") == "page-p2", "Ctrl+Shift+Tab in the same round: forward again",
          str(recent("n-recent-back")))
    d = load(outdir, "n-recent-kept")
    b = d and [x for x in d["widget"] if x["title"] == "page-b"]
    check(d and d["current"] == "page-a" and b and b[0]["state"] != "loaded",
          "letting go of Ctrl stays there; the tab passed on the way kept its place, "
          "and the sleeping tab was never woken",
          str(d and (d["current"], b)))
    w, at, pinned = place("n-moved-down")
    check(at is not None and not w[at]["pinned"] and at == len(pinned),
          ":ws-tab-move + on the last pinned row makes it the top normal tab",
          str([(x["title"], x["pinned"]) for x in w]))
    bad = errors_in(log)
    check(not bad, "no errors in qutebrowser's log (navigation)", "\n        ".join(bad[:8]))


def closing(work, base, outdir, check):
    """Closing the tab shown: the next awake one shows (never a sleeping
    one, which would load); with none awake, the space's empty page (no
    start page), as after a restart and in a new space."""
    print("Closing: the next awake tab, and the empty page")
    basedir = os.path.join(work, "qb-close")
    steps = [
        (2500, "ws-test-dump e-start"),
        # An address opened on the empty page: a new tab of the space.
        (300, f"open {base}/page/x1"),
        (1200, "ws-test-dump e-typed"),
        (300, f"open -t {base}/page/x2"),
        (700, f"open -t {base}/page/x3"),
        (700, f"open -t {base}/page/x4"),
        (700, f"open -t {base}/page/x5"),
        (900, "ws-tab-select page-x2 ;; ws-tab-unload"),
        (600, "ws-tab-select page-x4 ;; ws-tab-unload"),
        # x3 closed: x4 below sleeps, x5 is awake.
        (600, "ws-tab-select page-x3 ;; tab-close"),
        (900, "ws-test-dump e-next"),
        # --prev from x5: x4 and x2 above sleep, x1 is awake.
        (300, "tab-close --prev"),
        (900, "ws-test-dump e-prev"),
        # x1 closed: x2 and x4 sleep, none is awake.
        (300, "tab-close"),
        (900, "ws-test-dump e-empty"),
        (300, "tab-close"),
        (600, "ws-test-dump e-empty-close"),
        (300, "ws-new Other"),
        (600, "ws-test-dump e-new-space"),
        (300, f"open -t {base}/page/y1"),
        (900, "ws-switch Space"),
        (600, "ws-test-dump e-switch-empty"),
        (300, "ws-switch Other"),
        (600, "ws-test-dump e-switch-back"),
        (300, "ws-switch Space"),
    ]
    code, log = run_qutebrowser(work, basedir, steps, "close", 60)
    check(code == 0, "qutebrowser ran and quit (closing)", f"exit {code}")
    again = [(3000, "ws-test-dump e-restart")]
    code2, log2 = run_qutebrowser(work, basedir, again, "close2", 40)
    check(code2 == 0, "qutebrowser ran and quit (closing, again)",
          f"exit {code2}")

    def titles(d):
        return [w["title"] for w in d.get("widget", [])]

    def asleep(d, *names):
        states = {w["title"]: w["state"] for w in d.get("widget", [])}
        return all(states.get(n) in ("pending", "unloaded") for n in names)
    d = load(outdir, "e-start") or {}
    check(d.get("empty") and d.get("widget") == [] and d.get("empty_pane")
          and not d.get("store", {}).get("tabs")
          and d.get("url_text") == "Search or type a URL",
          "a new profile starts on the space's empty page: no start page, "
          "the address field empty", str((d.get("empty"), d.get("widget"),
                                          d.get("url_text"))))
    check(d.get("empty_pid") == 0 and d.get("renderers", 9) <= 1,
          "the empty page starts no page process",
          str((d.get("empty_pid"), d.get("renderers"))))
    d = load(outdir, "e-typed") or {}
    w = d.get("widget", [])
    got = [p for p, _ in REQUESTS if p == "/page/x1"]
    check(titles(d) == ["page-x1"] and w[0]["state"] == "loaded"
          and w[0]["container"] < 0 and not d.get("empty")
          and d.get("empty_at") is None and len(got) == 1,
          "an address opened on the empty page opens in a new tab of the "
          "space (its container: a temporary one), once; the empty page "
          "goes", str((w, d.get("empty_at"), got)))
    d = load(outdir, "e-next") or {}
    check(d.get("current") == "page-x5" and asleep(d, "page-x2", "page-x4")
          and titles(d) == ["page-x1", "page-x2", "page-x4", "page-x5"],
          "closing a tab shows the next awake one below, past a sleeping "
          "one (which stays asleep)", str((d.get("current"), d.get("widget"))))
    d = load(outdir, "e-prev") or {}
    check(d.get("current") == "page-x1" and asleep(d, "page-x2", "page-x4"),
          ":tab-close --prev shows the next awake one above, past sleeping "
          "ones", str((d.get("current"), d.get("widget"))))
    d = load(outdir, "e-empty") or {}
    normal = [t for t in d.get("store", {}).get("tabs", []) if not t["pinned"]]
    check(d.get("empty") and d.get("current") is None
          and titles(d) == ["page-x2", "page-x4"]
          and asleep(d, "page-x2", "page-x4") and len(normal) == 2
          and d.get("empty_at") == 2 and d.get("empty_pane")
          and d.get("empty_pid") == 0
          and d.get("url_text") == "Search or type a URL",
          "with only sleeping tabs left, the space shows its empty page: "
          "none wakes, no new tab opens", str((d.get("empty"), d.get("widget"),
                                               d.get("empty_at"))))
    d1 = load(outdir, "e-empty-close") or {}
    check(d1.get("empty") and titles(d1) == ["page-x2", "page-x4"],
          ":tab-close on the empty page does nothing", str(d1.get("widget")))
    d = load(outdir, "e-new-space") or {}
    check(d.get("active") == "Other" and d.get("empty")
          and d.get("widget") == [],
          "a new space shows its empty page (no start page)",
          str((d.get("active"), d.get("widget"))))
    d = load(outdir, "e-switch-empty") or {}
    check(d.get("active") == "Space" and d.get("empty")
          and asleep(d, "page-x2", "page-x4"),
          "back in a space left on its empty page: the empty page, its "
          "sleeping tabs still asleep", str((d.get("active"), d.get("widget"))))
    d = load(outdir, "e-switch-back") or {}
    check(d.get("active") == "Other" and d.get("current") == "page-y1"
          and not d.get("empty") and d.get("empty_at") is None,
          "and in the other space its tab again", str((d.get("active"),
                                                       d.get("current"))))
    d = load(outdir, "e-restart") or {}
    check(d.get("active") == "Space" and d.get("empty")
          and titles(d) == ["page-x2", "page-x4"]
          and asleep(d, "page-x2", "page-x4")
          and len(d.get("store", {}).get("tabs", [])) == 3
          and d.get("empty_pid") == 0 and d.get("renderers", 9) <= 1,
          "after a restart the space is back on its empty page: nothing "
          "loads, no start page", str((d.get("active"), d.get("empty"),
                                       d.get("widget"), d.get("renderers"))))
    bad = errors_in(log) + errors_in(log2)
    check(not bad, "no errors in qutebrowser's log (closing)",
          "\n        ".join(bad[:8]))


# The sync run's config: the test config with the sync on, against
# fake_mozilla.py, and commands for Zen's part on "another device".
SYNC_EXTRA = r'''
import json as _json
import urllib.request as _urlreq
_FAKE = @FAKE@
_OUT = @OUT@


def _fake_get():
    with _urlreq.urlopen(_FAKE + "/test/records") as r:
        return _json.load(r)


def ws_test_fake(label: str) -> None:
    """Write the fake server's records down (tests only)."""
    with open(os.path.join(_OUT, label + ".json"), "w") as f:
        _json.dump(_fake_get(), f, indent=1)


def _zen_tab(tab_id, url, **fields):
    data = {"tabId": tab_id, "url": url, "title": url.rsplit("/", 1)[-1],
            "icon": "", "containerGuid": None, "essential": False,
            "pinned": True, "workspaceUuid": "{zs}", "folderId": None,
            "staticLabel": None, "hasStaticIcon": False,
            "defaultContainer": False}
    data.update(fields)
    return {"id": tab_id, "kind": "tab", "data": data}


def ws_test_zen(action: str) -> None:
    """Zen changes the spaces on another device (tests only)."""
    now = _fake_get()
    records = []
    if action == "rename":
        space = now["{zs}"]
        space["data"]["name"] = "Zen Space 2"
        space["data"]["children"] = ["SP1", "ZF1"]
        folder = now["ZF1"]
        folder["data"]["children"] = ["ZP3", "ZP2"]
        records = [{"id": "{zs}", "cleartext": space},
                   {"id": "ZP3", "cleartext": _zen_tab(
                       "ZP3", _BASE + "/page/z3", folderId="ZF1")},
                   {"id": "ZF1", "cleartext": folder},
                   {"id": "ZP1", "deleted": True}]
    elif action == "later":
        folder = now["ZF1"]
        folder["data"]["name"] = "Docs 2"
        folder["data"]["children"] = ["ZP2"]
        space = now["{zs}"]
        space["data"]["children"] = ["ZP3", "SP1", "ZF1"]
        records = [{"id": "ZF1", "cleartext": folder},
                   {"id": "{zs}", "cleartext": space},
                   {"id": "ZP3", "cleartext": _zen_tab(
                       "ZP3", _BASE + "/page/z3")}]
    request = _urlreq.Request(
        _FAKE + "/test/put", method="POST",
        data=_json.dumps({"records": records}).encode(),
        headers={"Content-Type": "application/json"})
    _urlreq.urlopen(request).read()


if "ws-test-fake" not in _objects.commands:
    cmdutils.register(name="ws-test-fake")(ws_test_fake)
    cmdutils.register(name="ws-test-zen")(ws_test_zen)
'''

ZEN_CONTAINER = "11111111-2222-4333-8444-555555555555"


def zen_seed(fake, base):
    """What Zen put on the server: a space with a folder, pinned tabs (one
    in Zen's Jobs container), an Essential, a split view, the layout."""
    def tab(tab_id, page, **fields):
        data = {"tabId": tab_id, "url": f"{base}/page/{page}", "title": page,
                "icon": "", "containerGuid": None, "essential": False,
                "pinned": True, "workspaceUuid": "{zs}", "folderId": None,
                "staticLabel": None, "hasStaticIcon": False,
                "defaultContainer": False}
        data.update(fields)
        return {"id": tab_id, "cleartext": {"kind": "tab", "data": data}}
    fake.zen_put([
        {"id": ZEN_CONTAINER, "cleartext": {"kind": "container", "data": {
            "guid": ZEN_CONTAINER, "name": "Jobs", "icon": "briefcase",
            "color": "orange"}}},
        {"id": "{zs}", "cleartext": {"kind": "space", "data": {
            "uuid": "{zs}", "name": "Zen Space", "icon": "🧪", "theme": None,
            "containerGuid": None, "children": ["ZP1", "SP1", "ZF1"]}}},
        {"id": "ZF1", "cleartext": {"kind": "folder", "data": {
            "folderId": "ZF1", "name": "Docs", "icon": None,
            "workspaceUuid": "{zs}", "parentFolderId": None, "live": None,
            "children": ["ZP2"]}}},
        tab("ZP1", "z1"),
        tab("ZP2", "z2", folderId="ZF1", containerGuid=ZEN_CONTAINER,
            defaultContainer=True),
        tab("ZE1", "ze", essential=True, workspaceUuid=None),
        {"id": "SP1", "cleartext": {"kind": "split", "data": {
            "splitId": "SP1", "gridType": "grid", "pinned": True,
            "tabs": ["ZP1", "ZX"], "workspaceUuid": "{zs}",
            "folderId": None}}},
        {"id": "layout", "cleartext": {"kind": "layout", "data": {
            "spaces": ["{zs}"], "essentials": {"default": ["ZE1"]}}}},
    ])


def sync_config(work, fake, outdir, base, name, **options):
    """config.py with the sync on against the fake servers (fake_mozilla)."""
    import fake_mozilla
    with open(os.path.join(work, "config.py")) as f:
        text = f.read()
    helper = [sys.executable, os.path.join(fake_mozilla.ZENSYNC, "zensync.py")]
    options = dict({"helper": helper, "auth_url": fake.url,
                    "content_url": fake.url, "token_url": fake.url,
                    "profile_url": fake.url, "interval": 600}, **options)
    text = text.replace("workspaces.setup(c, config, width=240)",
                        f"workspaces.setup(c, config, width=240, "
                        f"sync={options!r})", 1)
    text += SYNC_EXTRA.replace("@FAKE@", repr(fake.url)).replace(
        "@OUT@", repr(outdir)) + f"\n_BASE = {base!r}\n"
    with open(os.path.join(work, name), "w") as f:
        f.write(text)


def sync_push(work, base, outdir, check):
    """The join most want: after signing in, "send these spaces and tabs?"
    yes. Nothing here changes; the account then holds exactly what is here
    (its other tabs, and those another Zen profile here still has, deleted;
    a container only it has, left alone)."""
    print("Sync with Zen: sending this profile's spaces to the account")
    import fake_mozilla
    fake = fake_mozilla.FakeMozilla().start()
    try:
        zen_seed(fake, base)
        # A Zen profile on "this computer", with tabs qutebrowser lacks.
        profile = os.path.join(work, "zen-push", "abc.Default")
        os.makedirs(profile)
        with open(os.path.join(profile, "zen-sessions.jsonlz4"), "wb") as f:
            f.write(mozlz4(json.dumps(zen_data("{old-zen}", "Old")).encode()))
        sync_config(work, fake, outdir, base, "config-push.py",
                    zen_profile=profile)
        steps = [
            (2500, f"open -t {base}/page/p1"),
            (700, "ws-new Mine"),
            (300, f"open -t {base}/page/p2"),
            (700, "ws-tab-pin"),
            (900, "ws-test-dump u-before"),
            (300, "ws-sync-login"),
            (4000, "ws-test-dump u-asked"),
            (300, "prompt-accept yes"),
            (5000, "ws-test-dump u-after ;; ws-test-fake u-server"),
        ]
        basedir = os.path.join(work, "qb-push")
        code, log = run_qutebrowser(work, basedir, steps, "push", 60,
                                    config="config-push.py")
        check(code == 0, "qutebrowser ran and quit (sending)", f"exit {code}")
    finally:
        fake.stop()

    def shape(label):
        d = load(outdir, label) or {}
        st = d.get("store", {})
        return d, (sorted((x["uuid"], x["name"]) for x in st.get("spaces", [])),
                   sorted((t["zenSyncId"], t["entries"][t["index"] - 1]["url"],
                           t["pinned"]) for t in st.get("tabs", [])),
                   sorted(c["name"] for c in st.get("containers", {})
                          .get("identities", [])))
    _, before = shape("u-before")
    asked, _ = shape("u-asked")
    after_d, after = shape("u-after")
    check(not (asked.get("sync") or {}).get("joined"),
          "after signing in it asks before anything syncs",
          str(asked.get("sync")))
    check(before == after and before[0] and "Jobs" not in after[2],
          "yes sends this profile's spaces: nothing here changes (no tab, "
          "space or container comes from the account)", str((before, after)))
    server = load(outdir, "u-server") or {}
    live = {k for k, v in server.items() if v}
    gone = {k for k, v in server.items() if v is None}
    mine = {t[0] for t in after[1]} | {u for u, _ in after[0]}
    jobs = [k for k, v in server.items() if v and v["kind"] == "container"]
    check(mine <= live and {"{zs}", "ZF1", "ZP1", "ZP2", "ZE1", "SP1"} <= gone
          and set(server["layout"]["data"]["spaces"]) == {u for u, _ in after[0]},
          "and the account then holds exactly these: its other spaces, "
          "folders, tabs and split views are deleted there",
          str((sorted(live), sorted(gone))))
    check({"{old-zen}", "ZF", "ZE", "ZP", "ZN"} <= gone,
          "the tabs the Zen profile here still has are deleted there too (so "
          "Zen, signed in again, doesn't send them back)", str(sorted(gone)))
    check(jobs == [ZEN_CONTAINER],
          "a container only the account has stays there, untouched",
          str(jobs))
    check((after_d.get("sync") or {}).get("status") == "ok"
          and glob.glob(os.path.join(work, "qb-push", "data",
                                     "workspaces-backup",
                                     "before-sync-join-*.json")),
          "it synced, and the workspaces were copied before joining",
          str(after_d.get("sync")))
    bad = errors_in(log)
    check(not bad, "no errors in qutebrowser's log (sending)",
          "\n        ".join(bad[:8]))


def sync_run(work, base, outdir, check):
    """Sync with Zen against fake Mozilla servers: the sign-in in a private
    window, joining, Zen's changes coming in, this profile's going out, a
    restart."""
    print("Sync with Zen: sign-in, join, changes both ways, a restart")
    import fake_mozilla
    fake = fake_mozilla.FakeMozilla().start()
    try:
        zen_seed(fake, base)
        sync_config(work, fake, outdir, base, "config-sync.py",
                    zen_profile=False)
        basedir = os.path.join(work, "qb-sync")
        steps = [
            (2500, f"open -t {base}/page/q1"),
            (900, "ws-test-dump s-start"),
            (300, "ws-sync-login"),
            (4000, "ws-test-dump s-login"),
            # "Send these spaces to the account?": no, this run merges.
            (300, "prompt-accept no"),
            (300, "ws-sync-join merge"),
            (5000, "ws-test-dump s-joined ;; ws-test-fake s-server-joined"),
            (300, "ws-test-zen rename"),
            (300, "ws-sync"),
            (4000, "ws-test-dump s-zen"),
            (300, "ws-tab-select page-q1 ;; tab-close"),
            (300, "ws-new Local2"),
            (300, f"open -t {base}/page/q2"),
            (1200, "ws-sync"),
            (4000, "ws-test-fake s-server-local ;; ws-test-dump s-local"),
        ]
        code, log = run_qutebrowser(work, basedir, steps, "sync", 90,
                                    config="config-sync.py")
        check(code == 0, "qutebrowser ran and quit (sync)", f"exit {code}")
        again = [
            (4000, "ws-test-dump s-restart"),
            (300, "ws-test-zen later"),
            (300, "ws-sync"),
            (4000, "ws-test-dump s-restart-synced ;; "
                   "ws-test-fake s-server-restart"),
        ]
        code2, log2 = run_qutebrowser(work, basedir, again, "sync2", 60,
                                      config="config-sync.py")
        check(code2 == 0, "qutebrowser ran and quit (sync, again)",
              f"exit {code2}")
    finally:
        fake.stop()

    def store_of(label):
        d = load(outdir, label) or {}
        return d, d.get("store", {})

    def tabs_by_id(store):
        return {t["zenSyncId"]: t for t in store.get("tabs", [])}

    d = load(outdir, "s-login") or {}
    s = d.get("sync") or {}
    check(s.get("signedIn") and s.get("email") == "user@example.com"
          and not s.get("joined"),
          "the sign-in: Mozilla's page (in a private window) ends on its "
          "success address; the code there signs in, and nothing syncs yet",
          str(s))
    d, st = store_of("s-joined")
    s = d.get("sync") or {}
    spaces = {x["uuid"]: x for x in st.get("spaces", [])}
    tabs = tabs_by_id(st)
    jobs = [c for c in st.get("containers", {}).get("identities", [])
            if c["name"] == "Jobs"]
    check(s.get("joined") and s.get("status") == "ok"
          and spaces.get("{zs}", {}).get("name") == "Zen Space"
          and len(spaces) == 2 and "ZP1" in tabs and "ZE1" in tabs
          and tabs.get("ZE1", {}).get("zenEssential")
          and tabs.get("ZP2", {}).get("groupId") == "ZF1"
          and jobs and tabs.get("ZP2", {}).get("userContextId")
          == jobs[0]["userContextId"],
          "joining (merge) brings Zen's space, folder, pinned tabs, Essential "
          "and container in, beside the space here",
          str((s, sorted(spaces), sorted(tabs))))
    check(s.get("held") == ["SP1"],
          "Zen's split view is held: kept on the server, not made here",
          str(s.get("held")))
    server = load(outdir, "s-server-joined") or {}
    mine = [r for r in server.values() if r and r["kind"] == "tab"
            and r["data"]["url"].endswith("/page/q1")]
    containers = [r for r in server.values() if r and r["kind"] == "container"]
    check(mine and mine[0]["data"]["pinned"] is False
          and server.get("SP1") and len(containers) == 1
          and server.get("ZP2", {}).get("data", {}).get("defaultContainer")
          is True and len(server.get("layout", {}).get("data", {})
                          .get("spaces", [])) == 2,
          "and sends what only this profile has (its space, its normal tab, "
          "the order); Zen's records keep what qutebrowser doesn't use, and "
          "the container isn't doubled",
          str((mine, sorted(server), len(containers))))
    d, st = store_of("s-zen")
    spaces = {x["uuid"]: x for x in st.get("spaces", [])}
    tabs = tabs_by_id(st)
    folder_tabs = [t["zenSyncId"] for t in st.get("tabs", [])
                   if t.get("groupId") == "ZF1"]
    check(spaces.get("{zs}", {}).get("name") == "Zen Space 2"
          and "ZP1" not in tabs and folder_tabs == ["ZP3", "ZP2"],
          "Zen's changes come in: a renamed space, a new tab in a folder (in "
          "Zen's order), a closed tab gone",
          str((spaces.get("{zs}", {}).get("name"), folder_tabs, sorted(tabs))))
    server = load(outdir, "s-server-local") or {}
    q1 = [k for k, r in server.items() if r is None]
    local2 = [r for r in server.values() if r and r["kind"] == "space"
              and r["data"]["name"] == "Local2"]
    q2 = [r for r in server.values() if r and r["kind"] == "tab"
          and r["data"]["url"].endswith("/page/q2")]
    check(local2 and q2 and q2[0]["data"]["workspaceUuid"]
          == local2[0]["data"]["uuid"] and len(q1) >= 2,
          "this profile's changes go to Zen: a new space with its tab, and "
          "a closed tab as a deletion", str((local2, q2, q1)))
    d, st = store_of("s-restart")
    s = d.get("sync") or {}
    check(s.get("signedIn") and s.get("joined")
          and "{zs}" in {x["uuid"] for x in st.get("spaces", [])},
          "after a restart it is still signed in and joined", str(s))
    d, st = store_of("s-restart-synced")
    folders = {f["id"]: f for f in st.get("folders", [])}
    tabs = tabs_by_id(st)
    check(folders.get("ZF1", {}).get("name") == "Docs 2"
          and tabs.get("ZP3", {}).get("groupId") is None
          and (d.get("sync") or {}).get("status") == "ok",
          "and later changes of Zen come in (a renamed folder, a tab moved "
          "out of it)", str((folders.get("ZF1"), tabs.get("ZP3"))))
    bad = errors_in(log) + errors_in(log2)
    check(not bad, "no errors in qutebrowser's log (sync)",
          "\n        ".join(bad[:8]))


def main():
    keep = "--keep" in sys.argv
    check = Checks()
    work = tempfile.mkdtemp(prefix="qb-workspaces-e2e-")
    outdir = os.path.join(work, "out")
    os.makedirs(outdir)
    pkgdir = os.path.join(work, "pkg")
    os.makedirs(pkgdir)
    os.symlink(PLUGIN, os.path.join(pkgdir, "workspaces"))
    with open(os.path.join(work, "config.py"), "w") as f:
        f.write(CONFIG.format(pkgdir=pkgdir, outdir=outdir,
                              pickfile=os.path.join(work, "pick.txt")))
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    basedir = os.path.join(work, "qb")

    if "--navigation" in sys.argv:   # only the navigation run
        navigation(work, base, outdir, check)
        return _finish(server, check, work, keep)
    if "--look" in sys.argv:         # only the look run
        look(work, base, outdir, check)
        return _finish(server, check, work, keep)
    if "--closing" in sys.argv:      # only the closing run
        closing(work, base, outdir, check)
        return _finish(server, check, work, keep)
    if "--sync" in sys.argv:         # only the sync runs
        sync_push(work, base, outdir, check)
        sync_run(work, base, outdir, check)
        return _finish(server, check, work, keep)

    # A made-up Zen profile to import in the second run.
    zen_dir = os.path.join(work, "zen", "abc.Default")
    os.makedirs(zen_dir)
    with open(os.path.join(zen_dir, "zen-sessions.jsonlz4"), "wb") as f:
        f.write(mozlz4(json.dumps(zen_data()).encode()))
    with open(os.path.join(zen_dir, "containers.json"), "w") as f:
        json.dump(CONTAINERS, f)

    print("Run 0: an existing qutebrowser session, and :config-source")
    basedir0 = os.path.join(work, "qb0")
    sessions = os.path.join(basedir0, "data", "sessions")
    os.makedirs(sessions)
    with open(os.path.join(sessions, "_autosave.yml"), "w") as f:
        f.write(OLD_SESSION.format(base=base))
    zero = [
        (3000, "ws-test-dump takeover"),
        (300, "config-source"),
        (800, "ws-new Second"),
        (600, "ws-test-dump reloaded"),
    ]
    code0, log0 = run_qutebrowser(work, basedir0, zero, "run0", 60)
    check(code0 == 0, "qutebrowser ran and quit (run 0)", f"exit {code0}")
    d = load(outdir, "takeover")
    check(d and d["spaces"] == ["Space"] and sorted(
        w["url"].rsplit("/", 1)[-1] for w in d["widget"]) == ["old1", "old2"],
        "the tabs qutebrowser had before come into the first space",
        str(d and [(w["title"], w["url"]) for w in d["widget"]]))
    d = load(outdir, "reloaded")
    check(d and d["spaces"] == ["Space", "Second"],
          "after :config-source the commands still work", str(d and d["spaces"]))
    bad = errors_in(log0)
    check(not bad, "no errors in qutebrowser's log (run 0)",
          "\n        ".join(bad[:8]))

    print("Run 1: building spaces, folders, essentials and containers")
    first = [
        (2500, "ws-test-dump start"),
        # A blank tab of its own (the space starts on its empty page).
        (300, "open -t about:blank"),
        (300, f"open -t {base}/page/a"),
        (700, f"open -t {base}/page/b"),
        (900, "ws-tab-pin"),
        (300, "ws-tab-folder Projects/Docs"),
        (300, "ws-test-dump pinned"),
        (300, "ws-new Work"),
        (500, f"open {base}/page/c"),
        (900, "ws-test-dump work"),
        (300, "ws-tab-essential"),
        (300, "ws-switch Space"),
        (700, "ws-test-dump space"),
        (300, "ws-folder-toggle --folder Projects/Docs"),
        (300, "ws-test-dump collapsed-kept"),
        (300, "tab-focus 3"),
        (500, "ws-test-dump collapsed"),
        (300, "ws-folder-toggle --folder Projects/Docs"),
        (300, "tab-focus 2"),
        (500, "tab-close"),
        (500, "ws-test-dump unloaded"),
        (300, "ws-container-new --color orange Jobs"),
        (300, "ws-container Jobs"),
        (300, f"open -t {base}/set?jobs"),
        (1500, f"open -t {base}/get?jobs"),
        (1200, "reload"),
        (1000, "ws-container none"),
        (300, f"open -t {base}/get?plain"),
        (1200, "ws-test-dump containers"),
        (300, "tab-move start"),
        (400, "ws-test-dump moved"),
        (300, "tab-focus -1"),
        (300, "tab-close"),
        (300, "undo"),
        (900, "ws-test-dump undone"),
        (300, f"open -p {base}/page/private"),
        (900, f"open -w {base}/page/other"),
        (1200, "ws-test-dump windows"),
    ]
    code1, log1 = run_qutebrowser(work, basedir, first, "run1", 90)
    check(code1 == 0, "qutebrowser ran and quit (run 1)", f"exit {code1}")

    d = load(outdir, "start")
    check(d and d["attached"] and d["spaces"] == ["Space"]
          and d["widget"] == [] and d["empty"] and not d["store"]["tabs"],
          "starts with one space on its empty page (no start page opens)",
          str(d and (d.get("spaces"), d.get("widget"), d.get("empty"))))
    d = load(outdir, "pinned")
    if d:
        titles = [w["title"] for w in d["widget"]]
        check(titles[:1] == ["page-b"] and d["widget"][0]["pinned"]
              and d["widget"][0]["qb_pinned"],
              "a pinned tab comes first and is pinned for qutebrowser too",
              str(titles))
        folders = [r for r in d["tree"] if r[2] == "folder"]
        check([r[1].split("  ", 1)[-1] for r in folders] == ["Projects", "Docs"]
              and folders[1][0] == 1,
              "the tab sits in Projects/Docs in the sidebar", str(d["tree"]))
    else:
        check(False, "dump 'pinned' written")
    d = load(outdir, "work")
    check(d and d["active"] == "Work" and [w["title"] for w in d["widget"]]
          == ["page-c"], "a new space shows only its own tab",
          str(d and [w["title"] for w in d["widget"]]))
    d = load(outdir, "space")
    if d:
        titles = [w["title"] for w in d["widget"]]
        check(titles == ["page-c", "page-b", "about:blank", "page-a"],
              "back in Space: essential first, then pinned, then normal tabs",
              str(titles))
        check(d["current"] == "page-b",
              "the space comes back to the tab last selected in it",
              str(d["current"]))
        check(d["essentials_grid"] == 1 and d["spacebar"] >= 3,
              "the sidebar shows the essential and both spaces")
        check(not any(w["loading"] for w in d["widget"]),
              "no tab is still marked as loading once its page is there",
              str([(w["title"], w["loading"]) for w in d["widget"]]))
        check(not any(w["changed_from_pin"] for w in d["widget"]),
              "a pinned tab on its own page isn't marked as moved away",
              str([(w["title"], w["changed_from_pin"]) for w in d["widget"]]))
    else:
        check(False, "dump 'space' written")
    d = load(outdir, "collapsed-kept")
    check(d and "page-b" in [w["title"] for w in d["widget"]],
          "a closed folder keeps showing its selected tab")
    d = load(outdir, "collapsed")
    check(d and [w["title"] for w in d["widget"]]
          == ["page-c", "about:blank", "page-a"],
          "a closed folder's tabs leave the tab list once another tab is selected",
          str(d and [w["title"] for w in d["widget"]]))
    d = load(outdir, "unloaded")
    if d:
        b = [w for w in d["widget"] if w["title"] == "page-b"]
        check(b and b[0]["state"] == "pending" and d["current"] != "page-b",
              ":tab-close on a pinned tab unloads it and selects another",
              str(d["widget"]))
    else:
        check(False, "dump 'unloaded' written")
    jobs_get = [c for p, c in REQUESTS if p.startswith("/get?jobs")]
    plain_get = [c for p, c in REQUESTS if p.startswith("/get?plain")]
    check(jobs_get and "ws=1" in jobs_get[-1],
          "a tab in the space's container sends the container's cookie",
          str(REQUESTS))
    check(plain_get and "ws=1" not in plain_get[0],
          "a tab with no container doesn't see the container's cookie",
          str(plain_get))
    d = load(outdir, "containers")
    if d:
        conts = {w["title"]: w["container"] for w in d["widget"]}
        check(conts.get("set?jobs") == 1 and conts.get("get?jobs") == 1
              and (conts.get("get?plain") or 0) < 0,
              "tabs open in the container their space says (none: a "
              "temporary one)", str(conts))
    d = load(outdir, "moved")
    if d:
        titles = [w["title"] for w in d["widget"]]
        check(titles[0] == "page-c" and titles[-1] != "get?plain"
              and "get?plain" in titles,
              ":tab-move start keeps the tab among the normal ones",
              str(titles))
    d = load(outdir, "undone")
    if d:
        titles = [w["title"] for w in d["widget"]]
        conts = {w["title"]: w["container"] for w in d["widget"]}
        check("get?jobs" in titles and conts.get("get?jobs") == 1,
              ":undo brings a closed tab back in its container", str(conts))
        b = [w for w in d["store"]["tabs"] if w["zenSyncId"] ==
             [x["id"] for x in d["widget"] if x["title"] == "page-b"][0]]
        check(b and b[0]["_zenPinnedInitialState"]["entry"]["url"].endswith(
              "/page/b"), "a tab pinned right after opening keeps its page",
              str(b and b[0]["_zenPinnedInitialState"]))
    d = load(outdir, "windows")
    if d:
        private = [w for w in d["windows"] if w["private"]]
        check(private and d["attached"] and "page-a" in
              [w["title"] for w in d["widget"]],
              "a private window has nothing to do with the spaces",
              str(d["windows"]))
    bad = errors_in(log1)
    check(not bad, "no errors in qutebrowser's log (run 1)", "\n        ".join(bad[:8]))

    print("Run 2: everything comes back, and Zen's spaces come over")
    second = [
        (3000, "ws-test-dump restored"),
        (300, "session-save --only-active-window snap"),
        (300, "ws-switch Work"),
        (700, "ws-test-dump restored-work"),
        (300, f"ws-import-zen {zen_dir}"),
        (900, "ws-test-dump imported"),
        (300, f"ws-import-zen {zen_dir}"),
        (900, "ws-test-dump imported-again"),
    ]
    code2, log2 = run_qutebrowser(work, basedir, second, "run2", 60)
    check(code2 == 0, "qutebrowser ran and quit (run 2)", f"exit {code2}")
    d = load(outdir, "restored")
    if d:
        titles = [w["title"] for w in d["widget"]]
        states = [w["state"] for w in d["widget"]]
        check(d["spaces"] == ["Space", "Work"] and d["active"] == "Space",
              "the spaces come back, and the space shown", str(d["spaces"]))
        check(titles[:2] == ["page-c", "page-b"] and "page-a" in titles,
              "the tabs come back in order", str(titles))
        check(states.count("loaded") == 1,
              "only the selected tab is loaded after a restart", str(states))
        check(d["renderers"] <= 2,
              "unloaded tabs start no page process",
              f"{d['renderers']} renderer processes")
        folders = [r for r in d["tree"] if r[2] == "folder"]
        check(len(folders) == 2, "the folders come back", str(d["tree"]))
        with open(d["file"]) as f:
            saved = json.load(f)
        check(all(k in saved for k in ("spaces", "tabs", "folders", "groups",
                                       "containers", "activeZenSpace")),
              "the file has Zen's layout", str(sorted(saved)))
        check(os.path.exists(os.path.join(os.path.dirname(d["file"]),
                                          "workspaces-backup", "clean.json")),
              "a backup is kept beside it")
    else:
        check(False, "dump 'restored' written")
    d = load(outdir, "restored")
    if d:
        others = [w for w in d["windows"] if not w["private"]
                  and any(u.endswith("/page/other") for u in w["urls"])]
        check(len(d["windows"]) == 2 and others and not any(
              w["private"] for w in d["windows"]),
              "another normal window comes back after a restart (a private one doesn't)",
              str(d["windows"]))
    snap = os.path.join(basedir, "data", "sessions", "snap.yml")
    try:
        with open(snap) as f:
            text = f.read()
    except OSError:
        text = ""
    check("/page/b" in text and "/page/a" in text,
          ":session-save keeps the tabs that aren't loaded yet", snap)
    d = load(outdir, "restored-work")
    check(d and [w["title"] for w in d["widget"]] == ["page-c"],
          "the other space comes back with its tabs",
          str(d and [w["title"] for w in d["widget"]]))
    d = load(outdir, "imported")
    if d:
        check("Zen Space" in d["spaces"] and d["active"] == "Work",
              ":ws-import-zen adds Zen's space", str(d["spaces"]))
        names = [c["name"] for c in d["store"]["containers"]["identities"]]
        check("Jobs" in names and "Personal" in names,
              "Zen's containers come along (named ones and Firefox's own)",
              str(names))
    else:
        check(False, "dump 'imported' written")
    d = load(outdir, "imported-again")
    check(d and d["spaces"].count("Zen Space") == 1,
          "importing again replaces it instead of adding it twice",
          str(d and d["spaces"]))
    bad = errors_in(log2)
    check(not bad, "no errors in qutebrowser's log (run 2)", "\n        ".join(bad[:8]))

    print("Run 3: every :ws- command once, and the sidebar's clicks and menus")
    basedir3 = os.path.join(work, "qb3")
    third = [
        # A normal tab of its own (the space starts on its empty page).
        (2500, "open -t about:blank"),
        (300, f"open -t {base}/page/r1"),
        (600, f"open -t {base}/page/r2"),
        (700, "ws-tab-folder Box"),
        (300, "ws-tab-rename Renamed"),
        (300, f"open {base}/page/r2b"),
        (900, "ws-test-dump r-changed"),
        (300, "ws-tab-replace-pin"),
        (300, f"open {base}/page/r2c"),
        (900, "ws-tab-reset"),
        (900, "ws-test-dump r-reset"),
        (300, "ws-tab-rename"),
        (300, "ws-folder-rename --folder Box Crate"),
        (300, "ws-folder-icon --folder Crate 📦"),
        (300, "ws-new --icon 🧰 Tools"),
        (500, "ws-icon 🔧"),
        (300, "ws-move -"),
        (300, "ws-next"),
        (300, "ws-prev"),
        (300, "ws-focus 2"),
        (500, "ws-test-dump r-spaces"),
        (300, "ws-tab-select r2b"),
        (300, "ws-tab-space Tools"),
        (600, "ws-test-dump r-moved"),
        (300, "ws-switch Tools"),
        (500, "ws-container-new --color red Shop"),
        (300, "ws-tab-container Shop"),
        (1200, "ws-test-dump r-container"),
        (300, "ws-container-rename --container Shop Store"),
        (300, "ws-container-delete --wipe Store"),
        (900, "ws-test-dump r-container-gone"),
        (300, "ws-switch Space"),
        (500, "ws-folder-new --with-tab Holder"),
        (300, "ws-folder-unpack --folder Holder"),
        (300, "ws-folder-new Empty"),
        (300, "ws-folder-delete --folder Empty"),
        (500, "prompt-accept yes"),
        (500, "ws-folder-new Lots"),
        (300, "ws-folder-collapse-all"),
        (300, "ws-tab-unload"),
        (600, "ws-tab-select r1"),
        (600, "ws-test-dump r-misc"),
        (300, "ws-test-ui"),
        (700, "prompt-accept Shiny"),
        (700, "ws-test-dump r-ui"),
        (300, "ws-sidebar hide"),
        (300, "ws-test-dump r-hidden"),
        (300, "ws-sidebar"),
        (300, "ws-clear"),
        (900, "ws-test-dump r-cleared"),
        (300, "ws-switch Tools"),
        (300, "ws-delete --force"),
        (900, "ws-test-dump r-deleted"),
        (300, "ws-save"),
    ]
    code3, log3 = run_qutebrowser(work, basedir3, third, "run3", 120)
    check(code3 == 0, "qutebrowser ran and quit (run 3)", f"exit {code3}")

    def tab_of(d, end):
        for t in d["store"]["tabs"]:
            if t["entries"][t["index"] - 1]["url"].endswith(end):
                return t
        return None
    d = load(outdir, "r-changed")
    if d:
        w = [x for x in d["widget"] if x["title"] == "Renamed"]
        check(w and w[0]["changed_from_pin"] and w[0]["pinned"],
              ":ws-tab-rename names a tab; leaving its pinned page marks it",
              str(d["widget"]))
    d = load(outdir, "r-reset")
    check(d and tab_of(d, "/page/r2b") is not None,
          ":ws-tab-replace-pin and :ws-tab-reset go back to the new pinned page",
          str(d and [x["url"] for x in d["widget"]]))
    d = load(outdir, "r-spaces")
    check(d and d["spaces"] == ["Tools", "Space"] and d["icons"][0] == "🔧"
          and d["active"] == "Space",
          ":ws-new, :ws-icon, :ws-move, :ws-next/prev/focus",
          str(d and (d["spaces"], d["icons"], d["active"])))
    check(d and "Crate" in d["folder_names"],
          ":ws-folder-rename", str(d and d["folder_names"]))
    d = load(outdir, "r-moved")
    if d:
        tools = [s["uuid"] for s in d["store"]["spaces"] if s["name"] == "Tools"][0]
        moved = tab_of(d, "/page/r2b")
        check(moved and moved["zenWorkspace"] == tools and moved["pinned"],
              ":ws-tab-space moves a pinned tab into another space's pinned tabs",
              str(moved and moved["zenWorkspace"]))
    d = load(outdir, "r-container")
    check(d and any(x["container"] > 0 for x in d["widget"]),
          ":ws-tab-container reopens the tab in the container",
          str(d and d["widget"]))
    d = load(outdir, "r-container-gone")
    check(d and not d["store"]["containers"]["identities"]
          and all(x["container"] < 0 for x in d["widget"])
          and d["store"]["qutebrowser"].get("wipeContainers"),
          ":ws-container-rename and :ws-container-delete (its tabs reopen in "
          "temporary ones)",
          str(d and (d["store"]["containers"], d["widget"])))
    d = load(outdir, "r-misc")
    check(d and d["folder_names"] == ["Crate", "Lots"],
          ":ws-folder-new, -unpack and -delete (asked first)",
          str(d and d["folder_names"]))
    check(d and d["current"] == "page-r1", ":ws-tab-select finds a tab by words",
          str(d and d["current"]))
    try:
        with open(os.path.join(outdir, "ui.json")) as f:
            ui = json.load(f)
    except OSError:
        ui = {}
    check(ui.get("menus", 0) >= 5 and all(ui.get(k) for k in (
        "clicked", "folder_toggled", "dropped_into_folder",
        "dropped_back_to_normal", "dropped_into_essentials", "space_button")),
        "the sidebar's menus build, and clicks and drops do what they say",
        str({k: v for k, v in ui.items() if k != "menu_texts"}))
    d = load(outdir, "r-ui")
    check(d and "Shiny" in d["spaces"],
          "a name typed into qutebrowser's prompt renames the space",
          str(d and d["spaces"]))
    d = load(outdir, "r-hidden")
    check(d and d["sidebar_shown"] is False, ":ws-sidebar hide",
          str(d and d.get("sidebar_shown")))
    d = load(outdir, "r-cleared")
    if d:
        space = [s for s in d["store"]["spaces"] if s["name"] == d["active"]][0]
        normals = [t for t in d["store"]["tabs"] if t["zenWorkspace"] == space["uuid"]
                   and not t["pinned"]]
        check(len(normals) <= 1, ":ws-clear closes the normal tabs",
              str([t["entries"][0]["url"] for t in normals]))
    d = load(outdir, "r-deleted")
    check(d and "Tools" not in d["spaces"], ":ws-delete --force",
          str(d and d["spaces"]))
    bad = errors_in(log3)
    check(not bad, "no errors in qutebrowser's log (run 3)",
          "\n        ".join(bad[:8]))

    print("Run 4: a running qutebrowser gets the workspaces by :config-source")
    flag = os.path.join(work, "plugin-on")
    with open(os.path.join(work, "config-live.py"), "w") as f:
        f.write(LIVE_CONFIG.format(flag=flag,
                                   main=os.path.join(work, "config.py")))
    fourth = [
        (2500, f"open -t {base}/page/live1"),
        (600, f"open -t {base}/page/live2"),
        (700, "ws-test-flag"),
        (300, "config-source"),
        (1500, "ws-test-dump live"),
        (300, "ws-new Later"),
        (500, f"open -t {base}/page/live3"),
        (900, "ws-test-dump live-later"),
        # Ctrl+Alt+Shift+K / J: the tab to the next / previous space, and
        # along with it (past the last space: the first).
        (300, "ws-tab-space --follow +"),
        (700, "ws-test-dump moved-next"),
        (300, "ws-tab-space --follow -"),
        (700, "ws-test-dump moved-back"),
    ]
    code4, log4 = run_qutebrowser(work, os.path.join(work, "qb4"), fourth,
                                  "run4", 60, config="config-live.py")
    check(code4 == 0, "qutebrowser ran and quit (run 4)", f"exit {code4}")
    d = load(outdir, "live")
    check(d and d.get("attached") and {"page-live1", "page-live2"} <= {
          w["title"] for w in d["widget"]},
          "the window that was open takes the workspaces, with its tabs",
          str(d and [w["title"] for w in d.get("widget", [])]))
    d = load(outdir, "live-later")
    check(d and d["spaces"] == ["Space", "Later"] and d["active"] == "Later"
          and "page-live3" in [w["title"] for w in d["widget"]],
          "the commands work there right away", str(d and d["spaces"]))
    for label, space in (("moved-next", "Space"), ("moved-back", "Later")):
        d = load(outdir, label) or {}
        tab = [t for t in d.get("store", {}).get("tabs", [])
               if t["entries"][t["index"] - 1]["url"].endswith("/page/live3")]
        uuid = [x["uuid"] for x in d.get("store", {}).get("spaces", [])
                if x["name"] == space]
        check(d.get("active") == space and d.get("current") == "page-live3"
              and tab and uuid and tab[0]["zenWorkspace"] == uuid[0],
              f":ws-tab-space --follow {'+' if space == 'Space' else '-'}: "
              f"the tab goes to {space} (going round), and so does the view",
              str((d.get("active"), d.get("current"))))
    bad = errors_in(log4)
    check(not bad, "no errors in qutebrowser's log (run 4)",
          "\n        ".join(bad[:8]))

    print("Run 5: the container picker (Alt+E, the runner)")
    basedir5 = os.path.join(work, "qb5")
    script = container_picker(work, os.path.join(basedir5, "config",
                                                 "userscripts"))
    if script is None:
        print("  skip  the container picker (needs nix-instantiate and jq)")
    else:
        fifth = [
            (2500, "ws-container-new --color orange Jobs"),
            (400, f"ws-open Jobs {base}/set?c5"),
            (1500, f"ws-open Jobs {base}/get?c5"),
            (1500, "ws-test-dump c5-open"),
            (300, "ws-test-pick New temporary container"),
            (300, "spawn --userscript matrix-containers tab"),
            (1500, "ws-test-dump c5-tab"),
            (300, "ws-test-pick Jobs"),
            (300, "spawn --userscript matrix-containers tab"),
            (1500, "ws-test-dump c5-tab-jobs"),
            (300, "ws-test-pick Jobs"),
            (300, "spawn --userscript matrix-containers space"),
            (1200, "ws-test-dump c5-space"),
            (300, f"ws-open none {base}/get?c5plain"),
            (1200, "ws-test-dump c5-none"),
        ]
        code5, log5 = run_qutebrowser(work, basedir5, fifth, "run5", 60)
        check(code5 == 0, "qutebrowser ran and quit (run 5)", f"exit {code5}")
        got = [c for p, c in REQUESTS if p == "/get?c5"]
        d = load(outdir, "c5-open")
        opened = [w for w in (d or {}).get("widget", [])
                  if (w["url"] or "").endswith("/get?c5")]
        check(opened and opened[0]["container"] == 1 and got
              and "ws=1" in got[0],
              ":ws-open: the tab opens in the container named, with its cookies",
              str((opened, got)))
        d = load(outdir, "c5-tab")
        reopened = [w for w in (d or {}).get("widget", [])
                    if (w["url"] or "").endswith("/get?c5")]
        check(reopened and reopened[0]["container"] < 0 and len(got) >= 2
              and "ws=1" not in got[1],
              "Alt+E: the tab opens again in a new temporary container, "
              "without its cookies", str((reopened, got)))
        d = load(outdir, "c5-tab-jobs")
        back = [w for w in (d or {}).get("widget", [])
                if (w["url"] or "").endswith("/get?c5")]
        check(back and back[0]["container"] == 1 and len(got) >= 3
              and "ws=1" in got[2],
              "Alt+E: and back in the container picked, with its cookies",
              str((back, got)))
        d = load(outdir, "c5-space")
        space = [x for x in (d or {}).get("store", {}).get("spaces", [])
                 if x["name"] == (d or {}).get("active")]
        check(space and space[0]["containerTabId"] == 1,
              "the runner's line sets the space's container", str(space))
        check(d and d.get("header_dot") == "#ff9f00",
              "the space's name shows its container's color (orange)",
              str(d and d.get("header_dot")))
        plain = [c for p, c in REQUESTS if p == "/get?c5plain"]
        d = load(outdir, "c5-none") or {}
        none = [w for w in d.get("widget", [])
                if (w["url"] or "").endswith("/get?c5plain")]
        check(plain and "ws=1" not in plain[0] and none
              and none[0]["container"] < 0,
              ":ws-open none opens a tab in a temporary container",
              str((plain, none)))
        bad = errors_in(log5)
        check(not bad, "no errors in qutebrowser's log (run 5)",
              "\n        ".join(bad[:8]))

    print("Run 6: temporary containers")
    basedir6 = os.path.join(work, "qb6")
    sixth = [
        (2500, f"ws-open temp {base}/set?t1"),
        (1500, f"ws-open temp {base}/get?t2"),
        (1500, "ws-test-dump t-two"),
        # ;; keeps the select and what follows together (timed commands can
        # run out of order when qutebrowser is busy).
        (300, "ws-tab-select set?t1 ;; tab-clone"),
        (1500, "ws-test-dump t-clone"),
        (300, f"open {base}/get?t1b"),
        (1200, "ws-test-dump t-clone-open"),
        (300, "ws-tab-select set?t1 ;; tab-close"),
        (500, "ws-tab-select get?t1b ;; tab-close"),
        (1500, "ws-test-dump t-closed"),
        (300, f"ws-open temp {base}/get?t3"),
        (1500, "ws-test-dump t-again"),
        (300, "ws-container temp"),
        (300, f"open -t {base}/get?t4"),
        (1500, "ws-test-dump t-space"),
        # A tab a page opens goes to the space's container, not the page's.
        (300, "ws-container-new Box"),
        (300, "ws-container Box"),
        (300, "ws-tab-select get?t4 ;; tab-clone"),
        (1500, "ws-test-dump t-clone-box"),
        (300, "set content.javascript.can_open_tabs_automatically true"),
        # The page has a cookie in its temporary container: it must not go
        # out with the request of the tab it opens.
        (300, f"ws-open temp {base}/set?w0"),
        (1500, f"ws-tab-select set?w0 ;; jseval -q window.open('{base}/get?w1')"),
        (2500, "ws-test-dump t-link-box"),
        # tabs.background false (this config) opens it in the background;
        # with true, in front.
        (300, "set tabs.background true"),
        (300, f"ws-tab-select set?w0 ;; jseval -q window.open('{base}/get?w2')"),
        (2500, "ws-test-dump t-link-front"),
        (300, "set tabs.background false"),
        # The space's last tab closed: its empty page, no new tab.
        (300, f"ws-new Lone ;; open -t {base}/page/lone"),
        (900, "ws-test-dump t-lone"),
        (300, "tab-close"),
        (900, "ws-test-dump t-lone-closed"),
    ]
    code6, log6 = run_qutebrowser(work, basedir6, sixth, "run6", 60)
    check(code6 == 0, "qutebrowser ran and quit (run 6)", f"exit {code6}")

    def conts(label):
        d = load(outdir, label) or {}
        return d, {w["title"]: w["container"] for w in d.get("widget", [])}

    def in_temp(label, container):
        d = load(outdir, label) or {}
        return [w["title"] for w in d.get("widget", [])
                if w["container"] == container]
    d, c = conts("t-two")
    t2 = [ck for p, ck in REQUESTS if p == "/get?t2"]
    # The start tab is in a temporary container too (the space has none).
    one, two = c.get("set?t1", 0), c.get("get?t2", 0)
    check(one < 0 and two < 0 and len(set(c.values())) == len(c)
          and {one, two} <= set(d.get("temp_profiles") or []),
          "each :ws-open temp gets a new temporary container", str(c))
    check(t2 and "ws=1" not in t2[0],
          "a temporary container doesn't see another one's cookies", str(t2))
    clone = in_temp("t-clone", one)
    t1b = [ck for p, ck in REQUESTS if p == "/get?t1b"]
    check(len(clone) == 2 and t1b and "ws=1" in t1b[0],
          "a tab opened from it (:tab-clone) shares its temporary container "
          "and its cookies", str((clone, t1b)))
    d, c = conts("t-closed")
    check(one not in c.values() and one not in d.get("temp_profiles", [one]),
          "its cookies go when its last tab closes (the profile is deleted)",
          str((c, d.get("temp_profiles"))))
    t3 = [ck for p, ck in REQUESTS if p == "/get?t3"]
    d, c = conts("t-again")
    check(c.get("get?t3") == one and t3 and "ws=1" not in t3[0],
          "the free number comes back, as a new empty container", str((c, t3)))
    d, c = conts("t-space")
    space = [x for x in d.get("store", {}).get("spaces", [])
             if x["name"] == d.get("active")]
    four = c.get("get?t4", 0)
    check(four < 0 and list(c.values()).count(four) == 1 and space
          and space[0].get("qutebrowserTemporaryTabs") is True
          and d.get("header_dot") == "temporary",
          ":ws-container temp: each new tab of the space in a new one, "
          "and the space's name shows a white dot",
          str((c, d.get("header_dot"))))
    d = load(outdir, "t-clone-box") or {}
    box = [i["userContextId"] for i in
           d.get("store", {}).get("containers", {}).get("identities", [])
           if i["name"] == "Box"]
    check(box and in_temp("t-clone-box", box[0]) == ["get?t4"]
          and in_temp("t-clone-box", four) == ["get?t4"],
          "a tab opened from a page of another container (:tab-clone) goes "
          "to the space's", str((box, conts("t-clone-box")[1])))
    d = load(outdir, "t-link-box") or {}
    w1 = [w for w in d.get("widget", [])
          if (w["url"] or "").endswith("/get?w1")]
    got_w1 = [ck for p, ck in REQUESTS if p == "/get?w1"]
    check(box and w1 and w1[0]["container"] == box[0]
          and w1[0]["state"] == "loaded" and d.get("current") == "set?w0"
          and got_w1 and not any("ws=1" in ck for ck in got_w1),
          "a tab a page opens (window.open) goes to the space's container, "
          "loading in the background, and no request of it goes out from "
          "the page's", str((w1, d.get("current"), got_w1)))
    d = load(outdir, "t-link-front") or {}
    w2 = [w for w in d.get("widget", [])
          if (w["url"] or "").endswith("/get?w2")]
    got_w2 = [ck for p, ck in REQUESTS if p == "/get?w2"]
    check(box and w2 and w2[0]["container"] == box[0]
          and d.get("current") == "get?w2" and got_w2
          and not any("ws=1" in ck for ck in got_w2),
          "and in front with tabs.background, selected",
          str((w2, d.get("current"), got_w2)))
    d0, d1 = load(outdir, "t-lone") or {}, load(outdir, "t-lone-closed") or {}
    ids0 = [w["id"] for w in d0.get("widget", []) if not w["essential"]]
    ids1 = [w["id"] for w in d1.get("widget", []) if not w["essential"]]
    check(len(ids0) == 1 and ids1 == [] and d1.get("empty")
          and d1.get("current") is None,
          "closing the space's last tab shows its empty page (no start page "
          "in a new tab)", str((ids0, ids1, d1.get("empty"), d1.get("current"))))
    seventh = [(3000, "ws-test-dump t-restored")]
    code7, log7 = run_qutebrowser(work, basedir6, seventh, "run6b", 40)
    d = load(outdir, "t-restored") or {}
    saved = {}
    for t in d.get("store", {}).get("tabs", []):
        saved.setdefault(t["entries"][t["index"] - 1]["url"].rsplit("/", 1)[-1],
                         []).append(t.get("qutebrowserTempContainer"))
    check(code7 == 0 and -two in saved.get("get?t2", [])
          and -four in saved.get("get?t4", []),
          "after a restart the tabs come back in temporary containers",
          str(saved))
    bad = errors_in(log6) + errors_in(log7)
    check(not bad, "no errors in qutebrowser's log (run 6)",
          "\n        ".join(bad[:8]))

    navigation(work, base, outdir, check)
    look(work, base, outdir, check)
    closing(work, base, outdir, check)
    sync_push(work, base, outdir, check)
    sync_run(work, base, outdir, check)
    return _finish(server, check, work, keep)


def _finish(server, check, work, keep):
    server.shutdown()
    print(f"\n{check.passed} passed, {check.failed} failed")
    if check.failed or keep:
        print(f"Logs and dumps kept in {work}")
    else:
        shutil.rmtree(work, ignore_errors=True)
    return 1 if check.failed else 0


if __name__ == "__main__":
    sys.exit(main())
