"""Everything that reaches into qutebrowser's own code.

qutebrowser has no plugin interface for this, so the workspaces wrap a few of
its functions (install() lists them) and use some of its internals. All of
that is in this file: when a qutebrowser update renames something, it breaks
here and is fixed here. Written against qutebrowser 3.7.

The wrappers ask the hooks object (manager.App) what to do. A hook that
fails is logged and treated as "do what qutebrowser does", so a bug in the
workspaces never stops a tab from opening or closing.
"""

import base64
import contextlib
import functools
import os

from qutebrowser.api import cmdutils, message
from qutebrowser.config import config as qbconfig
from qutebrowser.mainwindow import mainwindow
from qutebrowser.misc import objects, quitter, sessions
from qutebrowser.qt.core import QBuffer, QByteArray, QIODevice, QUrl
from qutebrowser.qt.gui import QIcon, QPixmap
from qutebrowser.utils import log, objreg, standarddir, urlutils, usertypes
from qutebrowser.utils import message as qbmessage

TESTED_WITH = "3.7"

# The state that must outlive a :config-source (which runs config.py, and so
# this package, again): kept on a qutebrowser module that is never reloaded.
_STATE_ATTR = "_matrix_workspaces"

register = cmdutils.register
argument = cmdutils.argument
CommandError = cmdutils.CommandError
Value = cmdutils.Value


class State:

    """What is set up once per qutebrowser process."""

    def __init__(self):
        self.patched = False
        self.webengine_patched = False
        self.commands = False
        self.hooks = None


def state():
    st = getattr(objects, _STATE_ATTR, None)
    if st is None:
        st = State()
        setattr(objects, _STATE_ATTR, st)
    return st


def _hooks():
    return state().hooks


def _safe(fn, *args, default=None):
    try:
        return fn(*args)
    except Exception:  # noqa: BLE001 - never break qutebrowser's own work
        log.misc.exception(f"workspaces: {getattr(fn, '__name__', fn)} failed")
        return default


class _Ctx:

    """Flags for the tabs being made right now."""

    container = None      # the container the next tab goes in (0: none)
    pending = False       # make it without showing it (no page process yet)
    no_view = False       # its page is never shown (the empty page)
    internal = 0          # >0 while the workspaces open or close tabs
    undo_queue = None     # the containers of the tabs :undo is bringing back
    rehome = None         # the container a tab a page opens goes to after


CTX = _Ctx()


@contextlib.contextmanager
def internal():
    CTX.internal += 1
    try:
        yield
    finally:
        CTX.internal -= 1


@contextlib.contextmanager
def opening(container, pending=False):
    old = CTX.container, CTX.pending
    CTX.container, CTX.pending = container, pending
    try:
        yield
    finally:
        CTX.container, CTX.pending = old


def take_undo_container():
    """(True, container) while :undo brings a tab back, else (False, None)."""
    if CTX.undo_queue:
        return True, CTX.undo_queue.pop(0)
    return False, None


# --- the wrappers -----------------------------------------------------------

def _wrap(owner, name, wrapper):
    orig = getattr(owner, name)

    @functools.wraps(orig)
    def patched(*args, **kwargs):
        return wrapper(orig, *args, **kwargs)
    setattr(owner, name, patched)


def install():
    """Wrap qutebrowser's functions (once per process, at config.py time)."""
    st = state()
    if st.patched:
        return
    from qutebrowser.browser import browsertab
    from qutebrowser.mainwindow import tabbedbrowser
    from qutebrowser.mainwindow.statusbar import bar as statusbar
    tb = tabbedbrowser.TabbedBrowser
    _wrap(statusbar.StatusBar, "_draw_widgets", _statusbar_drawn)
    _wrap(mainwindow.MainWindow, "__init__", _mainwindow_init)
    _wrap(mainwindow.MainWindow, "_add_widgets", _mainwindow_add_widgets)
    _wrap(sessions, "load_default", _load_default)
    _wrap(sessions, "shutdown", _sessions_shutdown)
    _wrap(sessions.SessionManager, "_save_autosave", _save_autosave)
    _wrap(sessions.SessionManager, "_save_tab", _save_tab)
    _wrap(sessions.SessionManager, "_save_all", _save_all)
    _wrap(quitter.Quitter, "restart", _restart)
    _wrap(tb, "tabopen", _tabopen)
    _wrap(tb, "tab_close_prompt_if_pinned", _close_prompt)
    _wrap(tb, "close_tab", _close_tab)
    _wrap(tb, "_remove_tab", _remove_tab)
    _wrap(tb, "undo", _undo)
    _wrap(tb, "shutdown", _tabbed_browser_shutdown)
    _wrap(tabbedbrowser.TabDeque, "prev", _deque_pick)
    _wrap(tabbedbrowser.TabDeque, "next", _deque_pick)
    _wrap(browsertab, "create", _create_tab)
    st.patched = True


def install_webengine():
    """Wrap the QtWebEngine parts (once qutebrowser has set them up)."""
    st = state()
    if st.webengine_patched:
        return
    from qutebrowser.browser import qtnetworkdownloads
    from qutebrowser.browser.webengine import (webenginesettings, webenginetab,
                                               webview)
    _wrap(webview.WebEngineView, "__init__", _view_init)
    _wrap(webview.WebEngineView, "createWindow", _view_create_window)
    _wrap(webenginetab.WebEngineTab, "_on_proxy_authentication_required",
          _proxy_login)
    _wrap(qtnetworkdownloads.DownloadManager, "get", _qtnetwork_download)
    orig_settings = webenginesettings._SettingsWrapper._settings

    @functools.wraps(orig_settings)
    def settings(self):
        yield from orig_settings(self)
        hooks = _hooks()
        if hooks is not None:
            for profile in _safe(hooks.container_profiles, default=[]) or []:
                yield profile.settings()
    webenginesettings._SettingsWrapper._settings = settings
    qbconfig.instance.changed.connect(_on_config_changed)
    st.webengine_patched = True


def _mainwindow_init(orig, self, *args, **kwargs):
    orig(self, *args, **kwargs)
    hooks = _hooks()
    if hooks is not None:
        _safe(hooks.window_created, self)


def _mainwindow_add_widgets(orig, self):
    # The sidebar host takes the tab widget's place in the window's layout.
    host = getattr(self, "_workspaces_host", None)
    if host is not None:
        self._vbox.removeWidget(host)
    orig(self)
    if host is not None:
        tabs = self.tabbed_browser.widget
        index = self._vbox.indexOf(tabs)
        self._vbox.removeWidget(tabs)
        host.set_content(tabs)
        self._vbox.insertWidget(index, host)


def _load_default(orig, name):
    hooks = _hooks()
    if hooks is not None and _safe(hooks.skip_session_restore, name,
                                   default=False):
        return None
    return orig(name)


def _sessions_shutdown(orig, session, last_window):
    hooks = _hooks()
    if hooks is not None:
        _safe(hooks.before_quit)
    return orig(session, last_window)


def _save_autosave(orig, self):
    hooks = _hooks()
    if hooks is not None and _safe(hooks.attached, default=False):
        return None     # the workspaces file is saved all the time anyway
    return orig(self)


def _save_tab(orig, self, tab, active, with_history=True):
    if is_blank(tab):
        return {_BLANK: True, "history": []}   # _save_all leaves it out
    hooks = _hooks()
    if hooks is not None:
        data = _safe(hooks.saved_tab_data, tab, active)
        if data is not None:
            return data
    return orig(self, tab, active, with_history=with_history)


def _save_all(orig, self, *args, **kwargs):
    # A saved session has no empty page.
    data = orig(self, *args, **kwargs)
    windows = []
    for win in data.get("windows", []):
        tabs = win.get("tabs", [])
        kept = [t for t in tabs if not t.get(_BLANK)]
        if tabs and not kept:
            continue
        win["tabs"] = kept
        windows.append(win)
    data["windows"] = windows
    return data


def _restart(orig, self, *args, **kwargs):
    hooks = _hooks()
    if hooks is not None:
        _safe(hooks.before_restart)
    return orig(self, *args, **kwargs)


def _tabopen(orig, self, url=None, background=None, related=True, idx=None):
    hooks = _hooks()
    if hooks is None or CTX.internal:
        return orig(self, url, background, related, idx)
    container = CTX.container
    if container is None:
        container = _safe(hooks.container_for_new_tab, self, related)
    old = CTX.container
    rehome, CTX.rehome = CTX.rehome, None
    CTX.container = container
    try:
        tab = orig(self, url, background, related, idx)
    finally:
        CTX.container = old
    _safe(hooks.tab_opened, self, tab, related, rehome)
    return tab


def _close_tab(orig, self, tab, **kwargs):
    # The tab shown makes way first: the next awake tab, or the space's
    # empty page (then the window is never down to this one tab, which
    # qutebrowser won't close). The empty page itself doesn't close.
    hooks = _hooks()
    if hooks is not None and not CTX.internal \
            and not kwargs.get("transfer") \
            and _safe(hooks.before_close, self, tab, default=False):
        return None
    return orig(self, tab, **kwargs)


_NO_TEXT = object()


def _close_prompt(orig, self, tab, force, yes_action, text=_NO_TEXT):
    # :tab-close and a middle click on a tab come here without a text; a
    # pinned tab of a space is then unloaded, not closed (as in Zen).
    # :tab-only passes its own text and keeps qutebrowser's question.
    hooks = _hooks()
    if (hooks is not None and not force and text is _NO_TEXT
            and _safe(hooks.close_pinned, self, tab, default=False)):
        return None
    if text is _NO_TEXT:
        return orig(self, tab, force, yes_action)
    return orig(self, tab, force, yes_action, text)


def _remove_tab(orig, self, tab, *, add_undo=True, new_undo=True,
                crashed=False):
    hooks = _hooks()
    container = None
    if hooks is not None and not CTX.internal:
        container = _safe(hooks.tab_closing, self, tab)
    last = self.undo_stack[-1][-1] if self.undo_stack and \
        self.undo_stack[-1] else None
    orig(self, tab, add_undo=add_undo, new_undo=new_undo, crashed=crashed)
    if container is not None and self.undo_stack and self.undo_stack[-1]:
        entry = self.undo_stack[-1][-1]
        if entry is not last:
            entry.workspaces_container = container


def _undo(orig, self, depth=1):
    if _hooks() is None or len(self.undo_stack) < depth:
        return orig(self, depth)
    entries = list(self.undo_stack[-depth])
    queue = [getattr(e, "workspaces_container", None) for e in reversed(entries)]
    if _undo_reuses_tab(self):
        queue = queue[1:]   # qutebrowser reuses the one blank tab for the first
    old = CTX.undo_queue
    CTX.undo_queue = queue
    try:
        return orig(self, depth)
    finally:
        CTX.undo_queue = old


def _undo_reuses_tab(tb):
    """Whether :undo brings the first tab back in the one tab there, as
    qutebrowser does (TabbedBrowser.undo) with tabs.last_close blank,
    startpage or default-page: an untouched page of that kind. Not the
    workspaces' empty page (it has no address)."""
    last_close = qbconfig.val.tabs.last_close
    if tb.widget.count() != 1 or last_close not in (
            "blank", "startpage", "default-page"):
        return False
    try:
        pages = {"blank": QUrl("about:blank"),
                 "startpage": qbconfig.val.url.start_pages[0],
                 "default-page": qbconfig.val.url.default_page}
        tab = tb.widget.widget(0)
        address = tab.url().toString().rstrip("/")
        return (bool(address)
                and address == pages[last_close].toString().rstrip("/")
                and len(tab.history) == 1)
    except Exception:  # noqa: BLE001 - then qutebrowser opens a new one
        return False


def _statusbar_drawn(orig, self):
    # qutebrowser puts the status bar's parts back (statusbar.widgets
    # changed): the window with the sidebar takes its own off again.
    orig(self)
    hooks = _hooks()
    if hooks is not None:
        _safe(hooks.statusbar_drawn, self)


def trim_statusbar(bar, trim):
    """Take the parts the sidebar shows (the address, back/forward, the tab
    number, the loading bar) off one window's status bar, or put back the
    ones statusbar.widgets names. Only that window: the setting stays."""
    if trim:
        for widget in (bar.url, bar.tabindex):
            widget.hide()
        for widget in (bar.backforward, bar.prog):
            widget.enabled = False
            widget.hide()
    else:
        bar._draw_widgets()


def status_bar(win):
    return getattr(win, "status", None)


def _tabbed_browser_shutdown(orig, self):
    hooks = _hooks()
    if hooks is not None:
        _safe(hooks.tabbed_browser_closing, self)
    return orig(self)


def _deque_pick(orig, self, *args, **kwargs):
    # "The last tab" (:tab-focus on the tab shown, stack-prev/next) skips the
    # tabs set aside in other spaces, instead of failing on them.
    hooks = _hooks()
    while True:
        tab = orig(self, *args, **kwargs)
        if hooks is None or not _safe(hooks.set_aside, tab, default=False):
            return tab


def _no_show():
    """Stands in for tab.show() while a tab is made without loading."""


def _create_tab(orig, *args, **kwargs):
    tab = orig(*args, **kwargs)
    if CTX.no_view:
        # Before the tab widget can show it: the first tab of an empty one
        # shows at once, and that would start its page process.
        _make_blank(tab)
    if CTX.pending:
        # tabopen() shows every new tab, which starts its page process even
        # with nothing to load. A pending tab stays hidden until selected.
        tab.show = _no_show
    return tab


def _view_init(orig, self, *, tabdata, win_id, private, parent=None):
    orig(self, tabdata=tabdata, win_id=win_id, private=private, parent=parent)
    container = CTX.container
    hooks = _hooks()
    if not container or private or hooks is None:
        return
    profile = _safe(hooks.profile_for, container)
    if profile is None:
        return
    from qutebrowser.browser.webengine import webview
    from qutebrowser.qt.gui import QPalette
    old = self.page()
    theme = self.style().standardPalette().color(QPalette.ColorRole.Base)
    page = webview.WebEnginePage(theme_color=theme, profile=profile,
                                 parent=self)
    self.setPage(page)
    old.deleteLater()
    _safe(hooks.page_created, container, page)


def _view_create_window(orig, self, wintype):
    # A page opening a window (a middle click, window.open): the new tab must
    # be in the same container (QtWebEngine needs the same profile).
    # It is then opened again in the space's container, at its address,
    # when that is another one (hooks.link_target).
    from qutebrowser.qt.webenginecore import QWebEnginePage
    hooks = _hooks()
    container, target = 0, None
    if hooks is not None:
        container = _safe(hooks.container_of_profile, self.page().profile(),
                          default=0) or 0
        target = _safe(hooks.link_target, self._win_id, container,
                       wintype == QWebEnginePage.WebWindowType.WebDialog)
    old = CTX.container, CTX.rehome
    CTX.container, CTX.rehome = container, target
    try:
        return orig(self, wintype)
    finally:
        CTX.container, CTX.rehome = old


def _on_config_changed(option):
    hooks = _hooks()
    if hooks is None:
        return
    for profile in _safe(hooks.container_profiles, default=[]) or []:
        _safe(profile.setter.update_setting, option)
    # qutebrowser set its settings on every profile again: the ones with a
    # VPN or Tor get theirs back (no DNS prefetch).
    _safe(hooks.enforce_routes)


def _proxy_login(orig, self, url, authenticator, proxy_host):
    # The proxy (matrix-qute-route) asks a profile to log in: its user name
    # is its way out (route.py). Other proxies get qutebrowser's question.
    hooks = _hooks()
    answer = None
    if hooks is not None:
        answer = _safe(hooks.proxy_login, self._widget.page().profile())
    if answer is None:
        return orig(self, url, authenticator, proxy_host)
    if answer is False:
        from qutebrowser.qt import sip
        from qutebrowser.qt.network import QAuthenticator
        sip.assign(authenticator, QAuthenticator())
        return None
    authenticator.setUser(answer[0])
    authenticator.setPassword(answer[1])
    return None


def _qtnetwork_download(orig, self, url, *args, **kwargs):
    # :download ADDRESS and the download hints (;d) go through qutebrowser's
    # own network code, which goes the way of all. From a tab with a way of
    # its own (a VPN, Tor), the tab's page downloads it instead, its way.
    hooks = _hooks()
    if hooks is not None and not args and kwargs.get("target") is None:
        page = _safe(hooks.routed_download_page)
        if page is not None:
            page.download(url)
            return None
    return orig(self, url, *args, **kwargs)


# --- containers --------------------------------------------------------------

def container_storage(container):
    return os.path.join(standarddir.data(), "webengine-containers",
                        str(container))


def make_profile(container):
    """A new (not yet set up) QtWebEngine profile for a container."""
    from qutebrowser.qt.webenginecore import QWebEngineProfile
    profile = QWebEngineProfile(f"workspaces-container-{container}",
                                objects.qapp)
    profile.setPersistentStoragePath(container_storage(container))
    profile.setCachePath(os.path.join(standarddir.cache(),
                                      "webengine-containers", str(container)))
    return profile


def make_temporary_profile():
    """A profile kept in memory only (no name: off the record), for a
    temporary container: its cookies and site data go when it is deleted."""
    from qutebrowser.qt.webenginecore import QWebEngineProfile
    return QWebEngineProfile(objects.qapp)


def init_profile(profile):
    """Set a profile up like qutebrowser's own (settings, adblock, downloads)."""
    from qutebrowser.browser.webengine import webenginesettings
    webenginesettings._init_profile(profile)


def tab_profile(tab):
    return tab._widget.page().profile()


def tab_page(tab):
    return tab._widget.page()


# --- VPN and Tor (route.py) ------------------------------------------------------

# A page with a VPN or Tor must not show the real address: WebRTC would find
# it (its UDP goes around the proxy). The page gets no WebRTC at all, as in
# Tor Browser; frames it makes itself get none either.
_NO_WEBRTC = r"""
(function () {
  "use strict";
  var names = ["RTCPeerConnection", "webkitRTCPeerConnection", "RTCDataChannel",
    "RTCSessionDescription", "RTCIceCandidate", "RTCRtpSender", "RTCRtpReceiver",
    "RTCRtpTransceiver", "RTCDtlsTransport", "RTCIceTransport", "RTCSctpTransport",
    "RTCCertificate", "RTCDTMFSender", "RTCStatsReport", "RTCTrackEvent",
    "RTCPeerConnectionIceEvent", "RTCPeerConnectionIceErrorEvent",
    "RTCDataChannelEvent", "RTCError", "RTCErrorEvent", "RTCRtpScriptTransform"];
  function scrub(w) {
    for (var i = 0; i < names.length; i++) {
      try {
        Object.defineProperty(w, names[i], {value: undefined, writable: false,
                                            configurable: false});
      } catch (e) {}
    }
  }
  scrub(window);
  [window.HTMLIFrameElement, window.HTMLFrameElement, window.HTMLObjectElement]
    .forEach(function (type) {
      if (!type) return;
      ["contentWindow", "contentDocument"].forEach(function (prop) {
        var d = Object.getOwnPropertyDescriptor(type.prototype, prop);
        if (!d || !d.get) return;
        var get = d.get;
        Object.defineProperty(type.prototype, prop, {
          configurable: false, enumerable: d.enumerable,
          get: function () {
            var v = get.call(this);
            try { scrub(prop === "contentWindow" ? v : v && v.defaultView); } catch (e) {}
            return v;
          }});
      });
    });
})();
"""
_NO_WEBRTC_NAME = "matrix-route-no-webrtc"


def base_profiles():
    """qutebrowser's own profiles (the default and the private one)."""
    from qutebrowser.browser.webengine import webenginesettings
    return [p for p in (webenginesettings.default_profile,
                        webenginesettings.private_profile) if p is not None]


def protect_profile(profile, on):
    """No WebRTC and no DNS prefetch (its lookups go around the proxy) for a
    profile whose pages go through a VPN or Tor; off: as qutebrowser has it."""
    from qutebrowser.qt.webenginecore import QWebEngineScript, QWebEngineSettings
    scripts = profile.scripts()
    found = scripts.find(_NO_WEBRTC_NAME)
    if on and not found:
        script = QWebEngineScript()
        script.setName(_NO_WEBRTC_NAME)
        script.setSourceCode(_NO_WEBRTC)
        script.setInjectionPoint(QWebEngineScript.InjectionPoint.DocumentCreation)
        script.setWorldId(QWebEngineScript.ScriptWorldId.MainWorld)
        script.setRunsOnSubFrames(True)
        scripts.insert(script)
    elif not on:
        for script in found:
            scripts.remove(script)
    if on:
        profile.settings().setAttribute(
            QWebEngineSettings.WebAttribute.DnsPrefetchEnabled, False)


def restore_setting(option):
    """qutebrowser's value of a setting, set on every profile again."""
    from qutebrowser.browser.webengine import webenginesettings
    webenginesettings._global_settings.update_setting(option)


def proxy_login_for_qtnetwork(port, user, password):
    """qutebrowser's own downloads (adblock lists, :download) log in to the
    proxy without asking: its answer is known before it is asked."""
    from qutebrowser.browser.webkit.network import networkmanager
    from qutebrowser.mainwindow import prompt
    from qutebrowser.qt.network import QNetworkProxy
    key = networkmanager.ProxyId(QNetworkProxy.ProxyType.HttpProxy,
                                 "127.0.0.1", port)
    networkmanager._proxy_auth_cache[key] = prompt.AuthInfo(user=user,
                                                            password=password)


def publish_route_all(way):
    """The way of all, for config.py's downloads hook (aria2c would go
    around it: while it is not direct, qutebrowser keeps its downloads)."""
    objects.matrix_route_all = way


def catch_first_navigation(tab, callback):
    """Stop a tab's first real navigation (not about:blank) before a request
    goes out, and hand its address to callback, once."""
    page = tab._widget.page()
    caught = []

    def on_request(navigation):
        url = navigation.url
        if caught or not navigation.is_main_frame or not url.isValid() \
                or url.toString() in ("", "about:blank"):
            return
        caught.append(url)
        navigation.accepted = False
        try:
            page.navigation_request.disconnect(on_request)
        except TypeError:
            pass
        _safe(callback, url.toString())
    page.navigation_request.connect(on_request)


def catch_loads(tab, callback):
    """Hand every address a tab is to open to callback (a QUrl) instead:
    the workspaces' empty page, which loads nothing. Its load_url (:open,
    :home) never reaches its page, which would start for it; a navigation
    that does is stopped before a request goes out (one qutebrowser refused
    stays refused; about:blank passes unless it was typed)."""
    def load_url(url, *_args, **_kwargs):
        _safe(callback, QUrl(url))
    tab.load_url = load_url
    page = tab._widget.page()
    typed = usertypes.NavigationRequest.Type.typed

    def on_request(navigation):
        url = navigation.url
        if not navigation.accepted or not navigation.is_main_frame \
                or not url.isValid():
            return
        if url.toString() in ("", "about:blank") \
                and navigation.navigation_type != typed:
            return
        navigation.accepted = False
        _safe(callback, QUrl(url))
    page.navigation_request.connect(on_request)


_BLANK = "_workspaces_blank"


def _never(*_args):
    return False


def _make_blank(tab):
    """A tab whose page never starts (the workspaces' empty page): its page
    is never shown, and nothing asks for its history (the status bar's
    back/forward would, on every tab change: QtWebEngine then starts the
    page's process). It shows only what the workspaces put in it, and stays
    out of saved sessions."""
    setattr(tab, _BLANK, True)
    tab.data.splitter.hide()
    tab.history.can_go_back = _never
    tab.history.can_go_forward = _never


def is_blank(tab):
    return bool(getattr(tab, _BLANK, False))


def alive(obj):
    """Whether a Qt object is still there (not deleted on Qt's side)."""
    from qutebrowser.qt import sip
    return obj is not None and not sip.isdeleted(obj)


def select_on_remove(tb):
    """Where qutebrowser goes when the tab shown closes: "next", "prev" or
    "last-used" (tabs.select_on_remove, or :tab-close --next/--prev/
    --opposite while that runs)."""
    from qutebrowser.qt.widgets import QTabBar
    behavior = tb.widget.tabBar().selectionBehaviorOnRemove()
    if behavior == QTabBar.SelectionBehavior.SelectLeftTab:
        return "prev"
    if behavior == QTabBar.SelectionBehavior.SelectPreviousTab:
        return "last-used"
    return "next"


# --- windows and tabs ----------------------------------------------------------

def windows():
    return list(objreg.window_registry.values())


def window_geometry(win):
    return base64.b64encode(bytes(win.saveGeometry())).decode("ascii")


def new_window(geometry=None):
    raw = QByteArray(base64.b64decode(geometry)) if geometry else None
    return mainwindow.MainWindow(private=False, geometry=raw)


def open_private_window(url):
    """A new private window showing url (the workspaces leave private
    windows alone): (window, tab)."""
    win = mainwindow.MainWindow(private=True)
    tab = win.tabbed_browser.tabopen(QUrl(url), background=False)
    win.show()
    return win, tab


def watch_navigation(tab, prefix, callback):
    """callback(address), once, when the tab's page is about to open an
    address starting with prefix (that navigation then doesn't happen), or,
    failing that, has opened one."""
    from qutebrowser.qt.core import QTimer
    seen = []

    def found(text):
        if not seen:
            seen.append(text)
            QTimer.singleShot(0, lambda: _safe(callback, text))

    def on_request(navigation):
        text = navigation.url.toString()
        if navigation.is_main_frame and text.startswith(prefix) and not seen:
            navigation.accepted = False
            found(text)

    def on_url(url):
        text = url.toString()
        if text.startswith(prefix):
            found(text)
    tab._widget.page().navigation_request.connect(on_request)
    tab.url_changed.connect(on_url)


def close_window(win):
    try:
        win.close()
    except RuntimeError:
        pass   # already gone


def set_host(win, host):
    """Put the sidebar host (or, with None, the plain tab widget) in the window."""
    old = getattr(win, "_workspaces_host", None)
    win._workspaces_host = host
    if old is not None and host is None:
        win._vbox.removeWidget(old)
    win._add_widgets()


def shutting_down(tb):
    return tb.is_shutting_down


def tabs(tb):
    return tb.widgets()


def count(tb):
    return tb.widget.count()


def index(tb, tab):
    return tb.widget.indexOf(tab)


def tab_at(tb, i):
    return tb.widget.widget(i)


def current(tb):
    return tb.widget.currentWidget()


def set_current(tb, tab):
    tb.widget.setCurrentWidget(tab)


def insert(tb, i, tab, title):
    tb.widget.insertTab(i, tab, title or "")


def move(tb, src, dst):
    tb.widget.tabBar().moveTab(src, dst)


@contextlib.contextmanager
def batch(tb):
    """Many tab moves at once: qutebrowser titles every tab after each insert
    or removal; here it does that once, at the end."""
    widget = tb.widget
    if "update_tab_titles" in widget.__dict__:   # already in a batch
        yield
        return
    widget.update_tab_titles = _no_titles
    widget.setUpdatesEnabled(False)
    try:
        yield
    finally:
        del widget.update_tab_titles
        widget.setUpdatesEnabled(True)
        if widget.count():
            widget.update_tab_titles()


def _no_titles():
    """Stands in for TabWidget.update_tab_titles during a batch."""


def take(tb, tab):
    """Take a tab out of the tab widget, keeping it alive (set aside)."""
    i = tb.widget.indexOf(tab)
    if i >= 0:
        tb.widget.removeTab(i)


def open_tab(tb, *, i=None, container=0, url=None, background=True,
             pending=False, no_view=False):
    """A tab opened by the workspaces themselves; no_view: one whose page
    never starts (the empty page, see _make_blank)."""
    old = CTX.no_view
    CTX.no_view = no_view
    try:
        with internal(), opening(container, pending):
            tab = tb.tabopen(QUrl(url) if url else None,
                             background=background, related=False, idx=i)
    finally:
        CTX.no_view = old
    if pending:
        tab.__dict__.pop("show", None)
    return tab


def destroy(tb, tab):
    """Close a tab for the workspaces: no undo entry, no close of the record."""
    with internal():
        if tb is not None and tb.widget.indexOf(tab) >= 0:
            tb._remove_tab(tab, add_undo=False)
        else:
            tab.pending_removal = True
            tab.private_api.shutdown()
            tab.deleteLater()


def application():
    """qutebrowser's QApplication."""
    return objects.qapp


def focus(tb):
    tab = tb.widget.currentWidget()
    if tab is not None:
        tab.setFocus()


def set_title(tb, tab, title):
    i = tb.widget.indexOf(tab)
    if i >= 0:
        tb.widget.set_page_title(i, title)


def set_icon(tb, tab, icon):
    i = tb.widget.indexOf(tab)
    if i >= 0 and icon is not None:
        tb.widget.setTabIcon(i, icon)


def set_pinned(tb, tab, on):
    """Mirror a space's pin on qutebrowser's own pin (so :tab-only keeps it)."""
    if tab.data.pinned == on:
        return
    if tb.widget.indexOf(tab) >= 0:
        tab.set_pinned(on)
    else:
        tab.data.pinned = on


def title(tab):
    return tab.title()


def url(tab):
    return tab.url().toString()


def fuzzy_url(text):
    """An address from what was typed: an address, or a search (as :open does)."""
    try:
        return urlutils.fuzzy_url(text, do_search=True)
    except urlutils.InvalidUrlError as e:
        raise CommandError(str(e)) from None


def url_completion(*args, info):
    """The completion :open has: history, bookmarks, quickmarks, search engines.

    For an argument after the first, qutebrowser passes the ones before it
    (:ws-open's container); the addresses don't depend on them.
    """
    del args
    from qutebrowser.completion.models import urlmodel
    return urlmodel.url(info=info)


def same_url(a, b):
    """Whether two addresses are the same page, however they are written."""
    if a == b:
        return True
    return bytes(QUrl(a).toEncoded()) == bytes(QUrl(b).toEncoded())


def loading(tab):
    return tab.load_status() == usertypes.LoadStatus.loading


def audible(tab):
    try:
        return tab.audio.is_recently_audible() and not tab.audio.is_muted()
    except Exception:  # noqa: BLE001 - not every backend has audio
        return False


def icon(tab):
    return tab.icon()


def save_tab(tab):
    """qutebrowser's session data for a tab (its history), or None."""
    try:
        return sessions.session_manager._save_tab(tab, active=False)
    except Exception:  # noqa: BLE001 - a broken history item
        log.misc.exception("workspaces: could not read a tab's history")
        return None


def load_tab(tab, data):
    sessions.session_manager._load_tab(tab, data)


def delete_session(name):
    try:
        sessions.session_manager.delete(name)
    except sessions.SessionError:
        pass


def forget_state_session():
    from qutebrowser.config import configfiles
    try:
        del configfiles.state["general"]["session"]
    except KeyError:
        pass


def is_private(win):
    return win.is_private


def tb_private(tb):
    return tb.is_private


def win_id(win):
    return win.win_id


# --- icons ------------------------------------------------------------------------

def icon_to_data(qicon, size=32):
    """A small PNG data: address of an icon, or None."""
    if qicon is None or qicon.isNull():
        return None
    pixmap = qicon.pixmap(size, size)
    if pixmap.isNull():
        return None
    buf = QBuffer()
    buf.open(QIODevice.OpenModeFlag.WriteOnly)
    pixmap.save(buf, "PNG")
    return "data:image/png;base64," + base64.b64encode(bytes(buf.data())).decode()


def icon_from_data(uri):
    if not uri or ";base64," not in uri:
        return None
    try:
        raw = base64.b64decode(uri.split(";base64,", 1)[1])
    except ValueError:
        return None
    pixmap = QPixmap()
    if not pixmap.loadFromData(raw):
        return None
    return QIcon(pixmap)


# --- config, messages, prompts -----------------------------------------------------

def conf():
    return qbconfig.val


def data_dir():
    return standarddir.data()


def info(text):
    message.info(text)


def warning(text):
    message.warning(text)


def error(text):
    message.error(text)


def log_error(text):
    """An error with its traceback in qutebrowser's log (not shown)."""
    log.misc.exception(text)


def ask_text(title, callback, default=""):
    qbmessage.ask_async(title, usertypes.PromptMode.text, callback,
                        default=default)


def confirm(title, yes_action, text=None):
    qbmessage.confirm_async(title=title, yes_action=yes_action,
                            default=False, text=text)


def option(name):
    """A qutebrowser setting's value now."""
    return qbconfig.instance.get(name)


def set_option(name, value):
    """Change a setting for this run only (not written to autoconfig.yml);
    config.py setting it again takes it back."""
    if qbconfig.instance.get_obj(name) != value:
        qbconfig.instance.set_obj(name, value, save_yaml=False)


def run_command(win, text):
    """Run a qutebrowser command line (":open …") in a window."""
    run_in(win.win_id, text)


def run_in(win_id, text):
    """Run a qutebrowser command line in the window with this id."""
    from qutebrowser.commands import runners
    runners.CommandRunner(win_id).run_safely(text)


def tab_font():
    """The font qutebrowser's tabs use (fonts.tabs.unselected)."""
    from qutebrowser.qt.gui import QFont
    font = qbconfig.val.fonts.tabs.unselected
    return QFont(font) if isinstance(font, QFont) else None


def stylesheet(widget, template):
    """A Qt stylesheet with {{ conf.… }} parts, kept up to date with the config."""
    from qutebrowser.config import stylesheet as qbstyle
    qbstyle.set_register(widget, template)


def completion(columns, categories):
    """A completion model: categories is [(name, [(text, …), …]), …]."""
    from qutebrowser.completion.models import completionmodel, listcategory
    model = completionmodel.CompletionModel(column_widths=columns)
    for name, rows in categories:
        model.add_category(listcategory.ListCategory(name, rows, sort=False))
    return model
