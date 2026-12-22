"""The workspaces at work in a qutebrowser window.

App answers the hooks qb.py's wrappers call, and attaches a Manager to the
first normal window. The Manager keeps the tab widget holding exactly the
rows the sidebar shows (Essentials, the space's pinned tabs outside closed
folders, its normal tabs, in that order), so qutebrowser's own tab commands
(next tab, tab number, :tab-only, :undo) work on what you see. Switching
spaces sets the shown tabs aside and puts the other space's in.

When the tab shown goes (closed, unloaded, moved away), the next awake tab
is shown, never a sleeping one (it would load). With none awake, the space
shows its empty page, as Zen does (its empty tab): a tab after the rows
that the sidebar doesn't show and that loads nothing; an address opened in
it opens in a new tab of the space. No start page opens for a space.

A tab of the store is in one of three states:
  unloaded  only in the store: another space's tab nobody opened yet, or a
            pinned tab that was closed;
  pending   a qutebrowser tab that was never shown, so it has no page
            process; it loads when it is selected;
  loaded    a working tab, in the tab widget or set aside.

Everything is saved (storage.py) a moment after it changes, and right away
when qutebrowser quits or the window closes.

VPN, Tor and custom DNS (route.py): a tab sent through one is opened again
in a temporary container that has that way (the proxy's login is the profile's),
and the tabs it opens stay in it; the way of all of qutebrowser is the
App's. The sidebar marks each tab with the way it goes.
"""

import contextlib
import functools
import os
import shutil

from qutebrowser.qt.core import QEvent, QObject, Qt, QTimer, pyqtSignal

from . import model, qb, route, sidebar, storage, sync, zen
from .model import ModelError

# A selection for _reconcile: no tab, the space's empty page.
EMPTY = object()

# Ctrl+Tab's round through the tabs used last ends after this long without a
# press, should Ctrl's release never be seen (ms).
RECENT_IDLE = 10000


class _CtrlWatch(QObject):

    """An event filter on all of qutebrowser while Ctrl+Tab goes through the
    tabs used last: calls back when Ctrl is let go, or pressed again (its
    release was missed), or the window loses the keyboard."""

    _ENDS = (QEvent.Type.WindowDeactivate, QEvent.Type.ApplicationDeactivate)

    def __init__(self, callback):
        super().__init__()
        self._callback = callback

    def eventFilter(self, obj, event):  # noqa: N802 - Qt's name
        kind = event.type()
        if kind in (QEvent.Type.KeyRelease, QEvent.Type.KeyPress):
            if event.key() == Qt.Key.Key_Control and not event.isAutoRepeat():
                QTimer.singleShot(0, self._callback)
        elif kind in self._ENDS:
            QTimer.singleShot(0, self._callback)
        return False


class ContainerProfiles:

    """One QtWebEngine profile (own cookies and storage) per container.

    A temporary container's (negative id) is kept in memory only, and is
    deleted, with its cookies and site data, when the last page using it is:
    its last tab closed, unloaded or reopened elsewhere. A tab that comes back
    to that number later gets a new, empty one.
    """

    def __init__(self, made=None):
        self._by_id = {}
        self._pages = {}      # temporary container -> pages using its profile
        self._made = made     # called with each new profile, once set up

    def get(self, container):
        if not container:
            return None
        profile = self._by_id.get(container)
        if profile is None:
            if container < 0:
                profile = qb.make_temporary_profile()
            else:
                profile = qb.make_profile(container)
            # Known before it is set up, so qutebrowser's settings reach it.
            self._by_id[container] = profile
            qb.init_profile(profile)
            if self._made is not None:
                self._made(profile)
        return profile

    def page_created(self, container, page):
        if container >= 0:
            return
        self._pages[container] = self._pages.get(container, 0) + 1
        page.destroyed.connect(functools.partial(self._page_gone, container))

    def _page_gone(self, container, *_):
        left = self._pages.get(container, 1) - 1
        if left > 0:
            self._pages[container] = left
            return
        self._pages.pop(container, None)
        profile = self._by_id.pop(container, None)
        if profile is not None:
            profile.deleteLater()

    def ids(self):
        return set(self._by_id)

    def all(self):
        return list(self._by_id.values())

    def container_of(self, profile):
        for container, known in self._by_id.items():
            if known is profile:
                return container
        return 0


class App:

    """The hooks object of qb.py: one per qutebrowser process."""

    def __init__(self, options):
        self.options = dict(options)
        self.file = storage.StoreFile(qb.data_dir())
        self.profiles = ContainerProfiles(made=self._profile_made)
        self.manager = None
        self._started = False
        # VPN and Tor: the proxy hears the way of all before any page loads.
        self.routes = route.Routes(self.options.get("routes"), qb.data_dir())
        self._protected_all = False
        self._route_timer = None
        self._route_seen = {}
        self._qtnetwork_login = False
        if self.routes.enabled:
            self.routes.secret()
            self.routes.write_state(wanted=[], force=True)
            qb.publish_route_all(self.routes.all)

    def apply_options(self, options):
        self.options.update(options)
        if self.manager is not None:
            self.manager.host.apply_options(self.options)

    def attach_existing(self):
        """Take a window that was open before the workspaces were set up."""
        if self.manager is not None:
            return
        for win in reversed(qb.windows()):
            if not qb.is_private(win):
                self.window_created(win)
                return

    # --- hooks -------------------------------------------------------------

    def attached(self):
        return self.manager is not None

    def window_created(self, win):
        qb.install_webengine()
        if self.routes.enabled and not self._qtnetwork_login:
            self._qtnetwork_login = True
            qb.proxy_login_for_qtnetwork(self.routes.port, "all.qute",
                                         self.routes.secret())
            self.enforce_routes()
        if (self.manager is not None or qb.is_private(win)
                or qb.conf().tabs.tabs_are_windows):
            return
        first = not self._started
        self._started = True
        self.manager = Manager(self, win, restore_others=first)

    def skip_session_restore(self, name):
        # The workspaces file holds the tabs; qutebrowser's own startup
        # session (crash autosave, :restart) would bring them in twice. With
        # no workspaces file yet, qutebrowser's session comes into the first
        # space.
        if name not in (None, "_autosave", "_restart"):
            return False
        if not self.file.has_data():
            return False
        qb.delete_session("_autosave")
        qb.delete_session("_restart")
        qb.forget_state_session()
        return True

    def before_quit(self):
        # The last save: qutebrowser closes its windows after this, and a
        # save then would miss the windows already closed.
        if self.manager is not None:
            self.manager.save_now(wait=True)
            self.manager.frozen = True

    def before_restart(self):
        if self.manager is not None:
            self.manager.save_now(wait=True)

    def statusbar_drawn(self, bar):
        man = self.manager
        if man is not None and qb.status_bar(man.win) is bar:
            man.host.status.drawn(bar)

    def tabbed_browser_closing(self, tb):
        if self.manager is not None and tb is self.manager.tb:
            self.manager.detach()
            self.manager = None

    def saved_tab_data(self, tab, active):
        if self.manager is None:
            return None
        return self.manager.saved_tab_data(tab, active)

    def container_for_new_tab(self, tb, related):
        undo, container = qb.take_undo_container()
        managed = self.manager is not None and tb is self.manager.tb
        if undo and container is not None:
            if managed and not container:
                return self.manager.space_container()
            return container
        if qb.tb_private(tb):
            return None
        if related and not undo:
            current = qb.current(tb)
            if current is not None:
                parent = self.profiles.container_of(qb.tab_profile(current))
                return self.manager.link_container(parent) if managed \
                    else parent
        if managed:
            return self.manager.space_container()
        return 0

    def link_target(self, win_id, parent, dialog):
        """A page of the workspaces' window opens a tab (a middle click,
        target=_blank): the container it belongs in, when that isn't the
        page's own. Its page has to start in the page's container
        (QtWebEngine), and is opened again in that one at its address.
        Pop-ups (dialog) stay, as a login window needs its opener."""
        man = self.manager
        if man is None or dialog or qb.win_id(man.win) != win_id:
            return None
        target = man.link_container(parent)
        return None if target == parent else target

    def tab_opened(self, tb, tab, related, rehome=None):
        if self.manager is not None and tb is self.manager.tb:
            self.manager.tab_opened(tab, rehome)

    def before_close(self, tb, tab):
        """True: the tab doesn't close (the space's empty page)."""
        if self.manager is not None and tb is self.manager.tb:
            return self.manager.before_close(tab)
        return False

    def set_aside(self, tab):
        """Whether a tab is one of ours, set aside (another space, a closed folder)."""
        man = self.manager
        return (man is not None and id(tab) in man.ids
                and qb.index(man.tb, tab) < 0)

    def tab_closing(self, tb, tab):
        if self.manager is not None and tb is self.manager.tb:
            return self.manager.tab_closing(tab)
        return self.profiles.container_of(qb.tab_profile(tab)) or None

    def close_pinned(self, tb, tab):
        if self.manager is not None and tb is self.manager.tb:
            return self.manager.close_pinned(tab)
        return False

    def profile_for(self, container):
        return self.profiles.get(container)

    def page_created(self, container, page):
        self.profiles.page_created(container, page)

    def container_profiles(self):
        return self.profiles.all()

    def container_of_profile(self, profile):
        return self.profiles.container_of(profile)

    def way_of_profile(self, profile):
        """The way out a profile's pages go (a way of route.py: "direct",
        "tor", "vpn:NAME", "dns"), for config.py's downloads hook: aria2c
        would go around anything but direct."""
        if not self.routes.enabled:
            return route.DIRECT
        return self.routes.effective(self.profiles.container_of(profile))

    # --- VPN and Tor --------------------------------------------------------------

    def proxy_login(self, profile):
        """The proxy's login for a page's profile: (user, password), False
        (refused too often: give up), or None (not ours: qutebrowser asks)."""
        if not self.routes.enabled:
            return None
        container = self.profiles.container_of(profile)
        return self.routes.login(id(profile), container, profile.isOffTheRecord())

    def _profile_made(self, profile):
        # qutebrowser set its settings on every profile again (init_profile).
        del profile
        self.enforce_routes()

    def enforce_routes(self):
        """No WebRTC and no DNS prefetch on the profiles whose pages go
        through a VPN or Tor: every one while all of qutebrowser does."""
        routes = self.routes
        if not routes.enabled:
            return
        everywhere = route.hides(routes.all)
        if self._protected_all and not everywhere:
            qb.restore_setting("content.dns_prefetch")
        self._protected_all = everywhere
        for profile in qb.base_profiles() + self.profiles.all():
            own = routes.of(self.profiles.container_of(profile))
            qb.protect_profile(profile, everywhere or route.hides(own))

    def routed_download_page(self):
        """The current tab's page when it has a way of its own (its
        downloads go that way), else None."""
        man = self.manager
        if man is None or not self.routes.enabled:
            return None
        tab = qb.current(man.tb)
        if tab is None:
            return None
        if not self.routes.of(self.profiles.container_of(qb.tab_profile(tab))):
            return None
        return qb.tab_page(tab)

    def watch_routes(self):
        """Read the proxy's status.json every second while a way is in use:
        the icons follow it, and a VPN or Tor that connects or fails is told."""
        from qutebrowser.qt.core import QTimer
        routes = self.routes
        if not routes.enabled:
            return
        if self._in_use():
            if self._route_timer is None:
                self._route_timer = QTimer()
                self._route_timer.setInterval(1000)
                self._route_timer.timeout.connect(self._route_tick)
                self._route_timer.start()
        elif self._route_timer is not None:
            self._route_timer.stop()
            self._route_timer = None
            self._route_seen.clear()

    def _in_use(self):
        """The ways in use that run something (a VPN, Tor), to follow."""
        routes = self.routes
        return {way for way in set(routes.wanted or []) | {routes.all}
                if route.kind(way) in (route.TOR, "vpn")}

    def _route_tick(self):
        changed = False
        for way in sorted(self._in_use()):
            state, error, progress = self.routes.state(way)
            now = (state, error, progress if state == "starting" else None)
            seen = self._route_seen.get(way)
            if seen == now:
                continue
            self._route_seen[way] = now
            changed = True
            if seen is not None and seen[0] == state:
                continue     # only Tor's progress moved
            if state == "up":
                qb.info(f"{route.short(way)}: connected.")
            elif state == "failed":
                qb.error(f"{route.short(way)} failed: {error}")
        for way in list(self._route_seen):
            if way not in self._in_use():
                del self._route_seen[way]
        if changed and self.manager is not None:
            self.manager.changed.emit()


class Manager(QObject):

    """The spaces of one window: its tabs, the sidebar and the saving."""

    changed = pyqtSignal()           # the tree changed: build the sidebar again
    tab_changed = pyqtSignal(str)    # one tab's title, icon or state changed
    current_changed = pyqtSignal()   # another tab is selected

    def __init__(self, app, win, restore_others=False):
        super().__init__()
        self.app = app
        self.win = win
        self.tb = win.tabbed_browser
        self.objs = {}        # tab id -> qutebrowser tab
        self.ids = {}         # id(qutebrowser tab) -> tab id
        self.pending = set()  # ids of tabs made but never loaded
        self._busy = 0
        self._later = False   # a _reconcile is due (see _reconcile_later)
        self._pin_guard = 0
        self._detached = False
        self.frozen = False   # quitting: saved for the last time already
        self._save_error_shown = False
        self._icons = {}
        self._rehome = {}     # tab id -> container it opens again in
        self._empty = None    # the empty page's tab (_empty_page)
        self.sync = None      # the sync with Zen (sync.ZenSync), if set up
        self._save_timer = self._timer(1500)
        self._slow_save_timer = self._timer(5000)
        self._recent = None       # Ctrl+Tab's round (cycle_recent), while Ctrl is held
        self._ctrl_watch = None
        self._recent_idle = QTimer(self)
        self._recent_idle.setSingleShot(True)
        self._recent_idle.setInterval(RECENT_IDLE)
        self._recent_idle.timeout.connect(self._commit_recent)

        data, source = app.file.load()
        self.store = model.Store.from_json(data) if data else model.Store.new()
        if data and source != app.file.path:
            QTimer.singleShot(0, lambda: qb.warning(
                "The workspaces came back from the backup "
                f"{os.path.basename(source)}: the saved file was missing or broken."))
        self._wipe_containers()
        self._claim_routes()

        self.host = sidebar.Host(self, app.options)
        qb.set_host(win, self.host)
        # Sync with Zen (sync.py), when the module gives its helper.
        options = app.options.get("sync")
        self.sync = sync.ZenSync(self, options) if options else None
        self.tb.widget.currentChanged.connect(self._on_current_changed)
        self.tb.widget.tabBar().tabMoved.connect(self._on_tab_moved)
        # The space's tab comes back, or its empty page (then qutebrowser
        # opens no start page; an address it was started with opens in a
        # new tab). A window open before the workspaces keeps its tab.
        self._reconcile(select=None if qb.current(self.tb) is not None
                        else self._first_selection())
        if restore_others:
            QTimer.singleShot(0, self._restore_other_windows)
        self.save_soon()

    def _timer(self, ms):
        timer = QTimer(self)
        timer.setSingleShot(True)
        timer.setInterval(ms)
        timer.timeout.connect(self.save_now)
        return timer

    # --- reading ----------------------------------------------------------------

    def id_of(self, tab):
        """The store id of a qutebrowser tab we know (None for others)."""
        if tab is None:
            return None
        tab_id = self.ids.get(id(tab))
        return tab_id if tab_id in self.store.tabs else None

    def current_id(self):
        return self.id_of(qb.current(self.tb))

    def state(self, tab_id):
        if tab_id not in self.objs:
            return "unloaded"
        return "pending" if tab_id in self.pending else "loaded"

    def title(self, tab_id):
        rec = self.store.tabs[tab_id]
        tab = self.objs.get(tab_id)
        if rec.static_label or tab is None or tab_id in self.pending:
            return rec.title
        return qb.title(tab) or qb.url(tab) or rec.title

    def icon(self, tab_id):
        tab = self.objs.get(tab_id)
        if tab is not None and tab_id not in self.pending:
            live = qb.icon(tab)
            if live is not None and not live.isNull():
                return live
        data = self.store.tabs[tab_id].image
        if not data:
            return None
        if data not in self._icons:
            self._icons[data] = qb.icon_from_data(data)
        return self._icons[data]

    def url(self, tab_id):
        tab = self.objs.get(tab_id)
        if tab is not None and tab_id not in self.pending and qb.url(tab):
            return qb.url(tab)
        return self.store.tabs[tab_id].url

    def loading(self, tab_id):
        tab = self.objs.get(tab_id)
        return tab is not None and tab_id not in self.pending and qb.loading(tab)

    def audible(self, tab_id):
        tab = self.objs.get(tab_id)
        return tab is not None and tab_id not in self.pending and qb.audible(tab)

    def changed_from_pin(self, tab_id):
        rec = self.store.tabs[tab_id]
        return bool(rec.pinned and rec.pin_initial and not qb.same_url(
            rec.pin_initial.get("url", ""), self.url(tab_id)))

    # --- keeping the tab widget in step ------------------------------------------

    def empty_tab(self):
        """The empty page's tab while there is one (it shows)."""
        return self._empty

    def empty_shown(self):
        """Whether the space shows its empty page (no tab is selected)."""
        return self._empty is not None and qb.current(self.tb) is self._empty

    def _first_selection(self):
        """At start: the tab last selected in the space shown, else its
        empty page (it was left on it)."""
        space = self.store.active_space
        rows = self.store.visible_rows(space.uuid, keep=space.selected)
        return space.selected if space.selected in rows else EMPTY

    def _reconcile_later(self):
        """Reconcile once qutebrowser is done with the signal being handled.

        Every action and the saving call flush() first, so nothing ever sees
        the tab widget between the change and the reconcile.
        """
        if not self._later:
            self._later = True
            QTimer.singleShot(0, self.flush)

    def flush(self):
        """Run a reconcile that is due now."""
        if self._later:
            self._reconcile()

    def _reconcile(self, select=None):
        """Make the tab widget hold exactly the visible rows, in order, and
        show select: a tab id, or EMPTY (the space's empty page). Without
        one the tab shown stays; when it left the space (closed, moved
        away), the next awake one shows, else the empty page."""
        self._later = False
        if self._detached:
            return
        st = self.store
        space = st.active_space
        self._adopt_strays()
        current = qb.current(self.tb)
        current_id = self.id_of(current)
        keep = None if select is EMPTY else (select or current_id)
        rows = st.visible_rows(space.uuid, keep=keep)
        if select is not EMPTY and select not in rows:
            if current_id in rows:
                select = current_id
            elif current is None or current is self._empty:
                select = EMPTY
            else:
                successor = self._successor(current, allowed=set(rows))
                select = EMPTY if successor is None else self.id_of(successor)
        self._busy += 1
        try:
            with qb.batch(self.tb):
                self._place_rows(rows, select)
        finally:
            self._busy -= 1
        tab_id = self.current_id()
        if tab_id in self.pending:
            self._load(tab_id)
        if select is EMPTY:
            space.selected = None
        elif tab_id is not None and (tab_id in st.essentials
                                     or st.tabs[tab_id].space == space.uuid):
            space.selected = tab_id
        self._update_wanted()
        self.changed.emit()

    def _place_rows(self, rows, select):
        """Put the rows into the tab widget, show select (EMPTY: the empty
        page, after the rows), and set the rest aside."""
        st = self.store
        if qb.count(self.tb) == 0:
            # The first tab in an empty widget is shown at once: make it
            # the one to show, so no other tab loads for nothing.
            if select is EMPTY:
                self._put_empty_page(0)
            elif select not in self.objs:
                self._make_pending(select, 0)
        for i, tab_id in enumerate(rows):
            tab = self.objs.get(tab_id)
            if tab is None:
                self._make_pending(tab_id, i)
                continue
            at = qb.index(self.tb, tab)
            if at == -1:
                qb.insert(self.tb, i, tab, self.title(tab_id))
                self._decorate(tab_id)
                continue
            if at != i:
                qb.move(self.tb, at, i)
            rec = st.tabs[tab_id]
            with self._pinning():
                qb.set_pinned(self.tb, tab, rec.pinned or rec.essential)
        if select is EMPTY:
            qb.set_current(self.tb, self._put_empty_page(len(rows)))
            kept = len(rows) + 1
        else:
            qb.set_current(self.tb, self.objs[select])
            kept = len(rows)
        while qb.count(self.tb) > kept:
            tab = qb.tab_at(self.tb, kept)
            if tab is self._empty:
                self._drop_empty_page()
            else:
                qb.take(self.tb, tab)

    # --- the empty page -----------------------------------------------------------

    def _put_empty_page(self, i):
        """The empty page's tab at place i of the tab widget."""
        tab = self._empty_page()
        at = qb.index(self.tb, tab)
        if at == -1:
            qb.insert(self.tb, i, tab, "")
        elif at != i:
            qb.move(self.tb, at, i)
        return tab

    def _empty_page(self):
        """The tab of the space's empty page (Zen's empty tab), made when it
        shows and closed when a tab shows again. The sidebar doesn't show
        it, and it loads nothing: its page never starts (no page process),
        a pane in the window's colors shows (sidebar.EmptyPage), and an
        address opened in it opens in a new tab of the space."""
        if qb.alive(self._empty):
            return self._empty
        tab = qb.open_tab(self.tb, i=qb.count(self.tb), pending=True,
                          no_view=True)
        sidebar.EmptyPage(self.host, tab)
        qb.catch_loads(tab, self._opened_on_empty)
        self._empty = tab
        return tab

    def _drop_empty_page(self):
        """A tab shows again: the empty page's tab closes, with any page
        process something started for it (a hint, a scroll there)."""
        tab, self._empty = self._empty, None
        if qb.alive(tab):
            qb.destroy(self.tb, tab)

    def _opened_on_empty(self, url):
        # Not from inside the page's navigation request.
        QTimer.singleShot(0, functools.partial(self._open_from_empty, url))

    def _open_from_empty(self, url):
        """An address opened on the empty page (:open, the address field):
        a new tab of the space shows it, in the space's container."""
        if not self._detached:
            self.tb.tabopen(url, background=False, related=False)

    # --- when the tab shown goes ----------------------------------------------------

    def _successor(self, tab, allowed=None, skip=()):
        """The tab to show when tab, the one shown, goes: an awake one, as
        qutebrowser's tabs.select_on_remove says (or :tab-close --prev,
        --next, --opposite): the next one down the sidebar, else up; the
        one above, else below; or the one used last. Never a sleeping one
        (it would load). None when none is awake: the empty page shows.

        allowed: only these tab ids (the rows still shown); skip: not these
        (they go too)."""
        shown = qb.tabs(self.tb)
        if tab not in shown:
            return None
        i = shown.index(tab)

        def awake(other):
            tab_id = self.id_of(other)
            return (other is not tab and tab_id is not None
                    and self.state(tab_id) == "loaded" and tab_id not in skip
                    and (allowed is None or tab_id in allowed))
        way = qb.select_on_remove(self.tb)
        if way == "last-used":
            used = [t for t in shown if awake(t)]
            return max(used, key=lambda t: self.store.tabs[
                self.id_of(t)].last_accessed or 0) if used else None
        below, above = shown[i + 1:], shown[:i][::-1]
        for other in (above + below if way == "prev" else below + above):
            if awake(other):
                return other
        return None

    def _leave(self, tab, skip=()):
        """tab, the one shown, is going (closed, unloaded): the next awake
        tab shows first, or the space's empty page (at the end; the
        reconcile after puts the rest in order: not now, while tabs that
        are going may still be in the tab widget)."""
        successor = self._successor(tab, skip=skip)
        if successor is None:
            successor = self._empty_page()
            if qb.index(self.tb, successor) < 0:
                qb.insert(self.tb, qb.count(self.tb), successor, "")
            self._reconcile_later()
        qb.set_current(self.tb, successor)

    def _adopt_strays(self):
        """Tabs in the widget the store doesn't know become normal tabs."""
        for tab in qb.tabs(self.tb):
            if tab is not self._empty and self.id_of(tab) is None:
                self.ids.pop(id(tab), None)
                self._record_for(tab)

    def _record_for(self, tab, index=None):
        st = self.store
        url = qb.url(tab) or "about:blank"
        rec = st.add_tab(st.active, index=index,
                         entries=[{"url": url, "title": qb.title(tab) or url}],
                         container=self.app.profiles.container_of(
                             qb.tab_profile(tab)),
                         last_accessed=model.now_ms())
        # A tab opened from one with a VPN or Tor is in its container: it
        # goes the same way.
        rec.route = self.app.routes.of(rec.container)
        self._adopt(rec.id, tab)
        return rec

    def _make_pending(self, tab_id, i):
        rec = self.store.tabs[tab_id]
        if not rec.container:
            # No tab runs without a container: one saved without (or from
            # Zen) gets a temporary one when it is opened.
            rec.container = self.new_temporary()
        tab = qb.open_tab(self.tb, i=i, container=rec.container, pending=True)
        self._adopt(tab_id, tab, pending=True)
        qb.set_title(self.tb, tab, rec.title)
        self._decorate(tab_id)
        return tab

    def _decorate(self, tab_id):
        rec = self.store.tabs[tab_id]
        tab = self.objs[tab_id]
        with self._pinning():
            qb.set_pinned(self.tb, tab, rec.pinned or rec.essential)
        if qb.conf().tabs.show != "never":
            # Each icon set makes the (hidden) tab bar measure every tab again.
            qb.set_icon(self.tb, tab, self.icon(tab_id))
        if rec.static_label:
            qb.set_title(self.tb, tab, rec.static_label)

    def _adopt(self, tab_id, tab, pending=False):
        self.objs[tab_id] = tab
        self.ids[id(tab)] = tab_id
        if pending:
            self.pending.add(tab_id)
        for signal, slot in ((tab.url_changed, self._on_tab_url),
                             (tab.title_changed, self._on_tab_title),
                             (tab.icon_changed, self._on_tab_icon),
                             (tab.load_status_changed, self._on_tab_state),
                             (tab.load_finished, self._on_tab_loaded),
                             (tab.pinned_changed, self._on_tab_pinned),
                             (tab.audio.recently_audible_changed,
                              self._on_tab_state)):
            signal.connect(functools.partial(slot, tab))

    def _forget(self, tab_id):
        self._rehome.pop(tab_id, None)
        tab = self.objs.pop(tab_id, None)
        if tab is not None:
            self.ids.pop(id(tab), None)
        self.pending.discard(tab_id)
        return tab

    def _load(self, tab_id):
        rec = self.store.tabs[tab_id]
        tab = self.objs[tab_id]
        self.pending.discard(tab_id)
        data = model.qb_from_entries(rec.entries, rec.index,
                                     pinned=rec.pinned or rec.essential)
        self._update_wanted()
        try:
            qb.load_tab(tab, data)
        except Exception:  # noqa: BLE001 - a history qutebrowser won't take
            tab.load_url(qb.QUrl(rec.url))
        self.tab_changed.emit(tab_id)

    def _capture(self, tab_id):
        """Copy a loaded tab's history into the store."""
        tab = self.objs.get(tab_id)
        if tab is None or tab_id in self.pending:
            return
        entries, index = model.entries_from_qb(qb.save_tab(tab))
        rec = self.store.tabs[tab_id]
        if entries:
            rec.entries, rec.index = entries, index
        live = qb.url(tab)
        if live and live != "about:blank" and rec.url in ("", "about:blank"):
            # Its first page is still loading: its history has none yet.
            rec.set_location(live, qb.title(tab) or live)

    @contextlib.contextmanager
    def _pinning(self):
        self._pin_guard += 1
        try:
            yield
        finally:
            self._pin_guard -= 1

    # --- what qutebrowser tells us ------------------------------------------------

    def _on_current_changed(self, i):
        if self._detached or i < 0:
            return
        tab = qb.tab_at(self.tb, i)
        if tab is not None and tab is self._empty:
            self.current_changed.emit()
            return
        tab_id = self.id_of(tab)
        if tab_id is None:
            return
        if tab_id in self.pending:
            self._load(tab_id)
        rec = self.store.tabs[tab_id]
        rec.last_accessed = model.now_ms()
        if not self._busy:
            space = self.store.active_space
            space.selected = tab_id
            shown = [self.id_of(t) for t in qb.tabs(self.tb)]
            if shown != self.store.visible_rows(space.uuid, keep=tab_id):
                # A tab of a closed folder was shown while selected.
                self._reconcile_later()
        self.current_changed.emit()
        self.save_soon(slow=True)

    def _on_tab_moved(self, src, dst):
        if self._busy or self._detached:
            return
        tab_id = self.id_of(qb.tab_at(self.tb, dst))
        if tab_id is None:
            return
        rows = [self.id_of(t) for t in qb.tabs(self.tb)]
        try:
            self._apply_widget_move(tab_id, rows)
        except ModelError as e:
            qb.error(str(e))
        self._reconcile_later()
        self.save_soon()

    def _apply_widget_move(self, tab_id, rows):
        """A tab moved in the tab widget: the same move in its section."""
        st = self.store

        def section(t):
            rec = st.tabs[t]
            return "e" if rec.essential else "p" if rec.pinned else "n"
        mine = section(tab_id)
        before = [t for t in rows[:rows.index(tab_id)]
                  if t is not None and t != tab_id and section(t) == mine]
        space = st.active
        if mine == "e":
            st.move(tab_id, model.ESSENTIALS, index=len(before))
        elif mine == "n":
            st.move(tab_id, model.normal_of(space), index=len(before))
        elif before:
            st.move(tab_id, st.where(before[-1]), after=before[-1])
        else:
            st.move(tab_id, model.pinned_of(space), index=0)

    def tab_opened(self, tab, rehome=None):
        if self._detached or id(tab) in self.ids:
            return
        self.flush()
        st = self.store
        rows = [self.id_of(t) for t in qb.tabs(self.tb)]
        at = qb.index(self.tb, tab)
        normal_before = sum(1 for t in rows[:at]
                            if t is not None and not st.tabs[t].pinned)
        rec = self._record_for(tab, index=normal_before)
        if rehome is not None:
            # Its page was made in the page's container (QtWebEngine wants
            # that): its first request is stopped, and it opens again at
            # that address in the space's container.
            self._rehome[rec.id] = rehome
            qb.catch_first_navigation(tab, functools.partial(
                self._caught_navigation, rec.id))
        if qb.current(self.tb) is tab:
            st.active_space.selected = rec.id
        self._reconcile()
        self.save_soon()

    def before_close(self, tab):
        """A tab is about to close (:tab-close, the sidebar's x, a middle
        click). The one shown makes way first: the next awake tab shows, or
        the space's empty page (no start page opens). True: it doesn't
        close, as it is the empty page."""
        if self._detached or qb.shutting_down(self.tb):
            return False
        if tab is self._empty:
            return True
        self.flush()
        if qb.current(self.tb) is tab:
            self._leave(tab)
        return False

    def tab_closing(self, tab):
        """qutebrowser closes a tab; returns its container for :undo."""
        if tab is self._empty:
            # Gone for good (:tab-give): made again when needed.
            self._empty = None
            self._reconcile_later()
            return None
        tab_id = self.id_of(tab)
        if tab_id is None:
            return None
        rec = self.store.tabs.get(tab_id)
        container = rec.container if rec else 0
        if self._detached or qb.shutting_down(self.tb):
            return container
        if qb.current(self.tb) is tab:
            # Closed another way (given to another window): it makes way
            # as with :tab-close.
            self._leave(tab)
        self._forget(tab_id)
        if rec is not None:
            self.store.remove_tab(tab_id)
        self._update_wanted()
        if qb.index(self.tb, tab) < 0:
            # A tab set aside closed itself (window.close() in another space).
            QTimer.singleShot(0, lambda: qb.destroy(None, tab))
        self._reconcile_later()
        self.save_soon()
        return container

    def close_pinned(self, tab):
        """:tab-close on a pinned tab or essential: unload it (Zen)."""
        self.flush()
        tab_id = self.id_of(tab)
        rec = self.store.tabs.get(tab_id) if tab_id else None
        if rec is None or not (rec.pinned or rec.essential):
            return False
        self.unload(tab_id, reset=True)
        return True

    def saved_tab_data(self, tab, active):
        tab_id = self.id_of(tab)
        if tab_id is None or tab_id not in self.pending:
            return None
        rec = self.store.tabs[tab_id]
        data = model.qb_from_entries(rec.entries, rec.index,
                                     pinned=rec.pinned or rec.essential)
        if active:
            data["active"] = True
        return data

    def _on_tab_url(self, tab, url):
        tab_id = self.id_of(tab)
        if tab_id is None:
            return
        if tab_id in self._rehome:
            # In case its first navigation wasn't caught (see tab_opened).
            text = url.toString() if hasattr(url, "toString") else str(url)
            if text and text != "about:blank":
                self._caught_navigation(tab_id, text)
        self.tab_changed.emit(tab_id)
        self.save_soon(slow=True)

    def _caught_navigation(self, tab_id, url):
        container = self._rehome.pop(tab_id, None)
        if container is not None:
            QTimer.singleShot(0, functools.partial(
                self._open_again_in, tab_id, url, container))

    def _open_again_in(self, tab_id, url, container):
        """A tab a page opened goes to the container it belongs in: a new
        tab there loads its address, in the background too, where it was."""
        rec = self.store.tabs.get(tab_id)
        tab = self.objs.get(tab_id)
        if rec is None or tab is None or self._detached:
            return
        at = qb.index(self.tb, tab)
        was_current = qb.current(self.tb) is tab
        rec.set_location(url)
        rec.container = container
        self._forget(tab_id)
        if at >= 0:
            self._adopt(tab_id, qb.open_tab(self.tb, i=at, container=container,
                                            url=url, background=not was_current))
            self._decorate(tab_id)
        qb.destroy(self.tb, tab)
        self._reconcile(select=tab_id if was_current else None)
        self.save_soon()

    def _on_tab_title(self, tab, _title):
        tab_id = self.id_of(tab)
        if tab_id is None:
            return
        rec = self.store.tabs[tab_id]
        if rec.static_label:
            qb.set_title(self.tb, tab, rec.static_label)
        self.tab_changed.emit(tab_id)
        self.save_soon(slow=True)

    def _on_tab_icon(self, tab, *_):
        tab_id = self.id_of(tab)
        if tab_id is None or tab_id in self.pending:
            return
        data = qb.icon_to_data(qb.icon(tab))
        if data:
            self.store.tabs[tab_id].image = data
        self.tab_changed.emit(tab_id)
        self.save_soon(slow=True)

    def _on_tab_state(self, tab, *_):
        tab_id = self.id_of(tab)
        if tab_id is not None:
            self.tab_changed.emit(tab_id)

    def _on_tab_loaded(self, tab, *_):
        tab_id = self.id_of(tab)
        if tab_id is not None:
            self.tab_changed.emit(tab_id)
            self.save_soon(slow=True)

    def _on_tab_pinned(self, tab, pinned):
        # :tab-pin pins or unpins the tab in its space too.
        if self._pin_guard or self._detached:
            return
        tab_id = self.id_of(tab)
        if tab_id is None:
            return
        rec = self.store.tabs[tab_id]
        if pinned == (rec.pinned or rec.essential):
            return
        self._capture(tab_id)
        if pinned:
            self.store.pin(tab_id)
        else:
            self.store.unpin(tab_id)
        self._after_change()

    def _after_change(self):
        self._reconcile()
        self.save_soon()

    # --- saving -------------------------------------------------------------------

    def save_soon(self, slow=False):
        if self._detached:
            return
        (self._slow_save_timer if slow else self._save_timer).start()
        if self.sync is not None:
            self.sync.note_change()

    def save_now(self, wait=False):
        """Save now: in the background, or (wait) before returning (quitting)."""
        if self._detached or self.frozen:
            return
        self.flush()
        self._save_timer.stop()
        self._slow_save_timer.stop()
        for tab_id in list(self.objs):
            self._capture(tab_id)
        self.store.ui.update(self.host.ui_state())
        self.store.ui["otherWindows"] = self._other_windows()
        self.app.file.save_in_background(self.store.to_json(),
                                         self._save_failed)
        if wait:
            self.app.file.wait()

    def _save_failed(self, error):
        # Called from the writing thread: show it from Qt's own.
        QTimer.singleShot(0, lambda: self._show_save_error(error))

    def _show_save_error(self, error):
        if not self._save_error_shown:
            self._save_error_shown = True
            qb.error(f"The workspaces could not be saved: {error}")

    def _other_windows(self):
        out = []
        for win in qb.windows():
            if win is self.win or qb.is_private(win):
                continue
            tb = win.tabbed_browser
            if qb.shutting_down(tb):
                continue
            tabs, active = [], 0
            for tab in qb.tabs(tb):
                data = qb.save_tab(tab)
                if data and data.get("history"):
                    if tab is qb.current(tb):
                        active = len(tabs)
                    tabs.append(data)
            if tabs:
                out.append({"geometry": qb.window_geometry(win), "tabs": tabs,
                            "active": active})
        return out

    def _restore_other_windows(self):
        for saved in self.store.ui.pop("otherWindows", None) or []:
            try:
                win = qb.new_window(saved.get("geometry"))
                tb = win.tabbed_browser
                made = []
                for data in saved.get("tabs") or []:
                    tab = tb.tabopen(None, background=False)
                    qb.load_tab(tab, data)
                    made.append(tab)
                active = saved.get("active", 0)
                if made:
                    qb.set_current(tb, made[min(active, len(made) - 1)])
                win.show()
            except Exception:  # noqa: BLE001 - one broken window, not all
                qb.error("A window of the last session could not be restored.")

    def detach(self):
        """The window closes: save, and close the tabs set aside."""
        self._commit_recent()
        self.save_now(wait=True)
        if self.sync is not None:
            self.sync.stop()
        self._detached = True
        self._save_timer.stop()
        self._slow_save_timer.stop()
        for tab_id, tab in list(self.objs.items()):
            if qb.index(self.tb, tab) < 0:
                qb.destroy(None, tab)
        empty, self._empty = self._empty, None
        if qb.alive(empty) and qb.index(self.tb, empty) < 0:
            qb.destroy(None, empty)
        self.objs.clear()
        self.ids.clear()
        self.pending.clear()

    def _wipe_containers(self):
        for container in self.store.ui.pop("wipeContainers", []) or []:
            shutil.rmtree(qb.container_storage(container), ignore_errors=True)

    # --- sync with Zen ---------------------------------------------------------------

    def apply_sync(self, fn):
        """Run fn (zen_sync's apply or join, through sync.Host) on the store,
        then bring the tab widget and the sidebar in line, once."""
        self.flush()
        if self.sync is not None:
            self.sync.applying = True
        try:
            result = fn()
        finally:
            if self.sync is not None:
                self.sync.applying = False
        self._reconcile()
        self.save_soon()
        return result

    def capture_all(self):
        """Copy every open page's address and history into the store (the
        sync's records are made from the store)."""
        self.flush()
        for tab_id in list(self.objs):
            self._capture(tab_id)

    def drop_tab(self, tab_id):
        """Close a tab Zen closed elsewhere (no undo entry; the tab shown
        makes way first)."""
        if tab_id in self.store.tabs:
            self._drop_object(tab_id)
            self.store.remove_tab(tab_id)

    def drop_folder(self, folder_id):
        """Remove a folder Zen deleted elsewhere, with its tabs."""
        if folder_id not in self.store.folders:
            return
        going = self.store.folder_tabs(folder_id)
        for tab_id in going:
            self._drop_object(tab_id, skip=going)
        self.store.remove_folder(folder_id, keep_items=False)

    # --- spaces ----------------------------------------------------------------------

    def switch(self, uuid, select=None):
        """Show another space (and select a tab of it): the tab last
        selected there; without one (it showed its empty page, or that tab
        went), the awake tab of its own used last, else its empty page.
        Nothing loads for that, and no start page opens."""
        st = self.store
        if uuid != st.active:
            old = st.active_space
            current = self.current_id()
            if current is not None and (current in st.essentials
                                        or st.tabs[current].space == old.uuid):
                old.selected = current
            st.set_active(uuid)
        space = st.active_space
        rows = st.visible_rows(space.uuid, keep=select or space.selected)
        if select is None:
            if space.selected in rows:
                select = space.selected
            else:
                awake = [r for r in rows if r not in st.essentials
                         and self.state(r) == "loaded"]
                select = max(awake, key=lambda r: st.tabs[r].last_accessed
                             or 0) if awake else EMPTY
        self._reconcile(select=select)
        qb.focus(self.tb)
        self.save_soon()

    def space_by(self, step):
        """The space step places after (or, negative, before) the one shown,
        going round from the last to the first."""
        st = self.store
        return st.spaces[(st.space_index(st.active) + step) % len(st.spaces)]

    def switch_by(self, step):
        self.switch(self.space_by(step).uuid)

    def new_space(self, name, icon=None, container=0):
        st = self.store
        space = st.add_space(name, icon=icon,
                             index=st.space_index(st.active) + 1)
        self._set_space_container(space, container)
        self.switch(space.uuid)
        return space

    @staticmethod
    def _set_space_container(space, container):
        """A space's container for new tabs: a container, none (0), or
        NEW_TEMPORARY: a new temporary container for each new tab."""
        if container == model.NEW_TEMPORARY:
            space.container, space.temporary = 0, True
        elif isinstance(container, int) and container < 0:
            raise ModelError("A space opens its tabs in a container that stays, "
                             "or in a new temporary one each (temp).")
        else:
            space.container, space.temporary = container, False

    def delete_space(self, uuid):
        st = self.store
        if len(st.spaces) == 1:
            raise ModelError("The last space can't be removed.")
        if uuid == st.active:
            # Show the space beside it first: its tabs are then set aside.
            i = st.space_index(uuid)
            other = st.spaces[i + 1 if i + 1 < len(st.spaces) else i - 1]
            self.switch(other.uuid)
        for tab_id in st.space_tabs(uuid):
            self._drop_object(tab_id)
        st.remove_space(uuid)
        self._after_change()

    def move_space(self, uuid, step):
        st = self.store
        st.move_space(uuid, st.space_index(uuid) + step)
        self.changed.emit()
        self.save_soon()

    def edit_space(self, uuid, name=None, icon=None, container=None):
        space = self.store.space(uuid)
        if name is not None:
            space.name = name.strip() or space.name
        if icon is not None:
            space.icon = icon.strip() or None
        if container is not None:
            self._set_space_container(space, container)
        self.changed.emit()
        self.save_soon()

    def set_theme(self, uuid, colors):
        """A space's colors, kept in Zen's layout (theme.make_theme)."""
        self.store.space(uuid).theme = colors
        self.changed.emit()
        self.save_soon()

    def clear_space(self):
        """Close every normal tab of the shown space (Zen's Clear). One of
        them shown makes way first for an awake pinned tab or Essential,
        else the empty page."""
        normal = list(self.store.active_space.normal)
        current = qb.current(self.tb)
        if self.id_of(current) in normal:
            self._leave(current, skip=set(normal))
        first = True
        for tab_id in normal:
            tab = self.objs.get(tab_id)
            if tab is not None and qb.index(self.tb, tab) >= 0:
                self.tb.close_tab(tab, new_undo=first)
                first = False
            else:
                self._drop_object(tab_id)
                self.store.remove_tab(tab_id)
        self._after_change()

    # --- tabs -------------------------------------------------------------------------

    def select(self, tab_id):
        rec = self.store.tab(tab_id)
        if not rec.essential and rec.space != self.store.active:
            self.switch(rec.space, select=tab_id)
            return
        self._reconcile(select=tab_id)
        qb.focus(self.tb)

    # --- Ctrl+Tab: the tabs used last ------------------------------------------------

    def _recent_order(self):
        """The awake tabs of the space shown and the Essentials, the one used
        last first (the tab shown, then the one before it, …)."""
        st = self.store
        current = self.current_id()
        candidates = [t for t in list(st.essentials) + st.space_tabs(st.active)
                      if t == current or self.state(t) == "loaded"]
        rest = sorted((t for t in candidates if t != current),
                      key=lambda t: st.tabs[t].last_accessed or 0, reverse=True)
        return ([current] if current in candidates else []) + rest

    def cycle_recent(self, step):
        """Select the tab used before this one (step 1), as Ctrl+Tab does in
        Zen: while Ctrl is held, each press goes one further back through the
        tabs used last (a negative step: forward again); letting go of Ctrl
        stays on that tab, which becomes the last used. The tabs passed on
        the way keep their place in that order. Only awake tabs of the space
        shown and the Essentials (a sleeping one would load)."""
        cyc = self._recent
        if cyc is not None:
            order = [t for t in cyc["order"]
                     if t in self.store.tabs and self.state(t) == "loaded"]
            if self.current_id() not in order:
                self._commit_recent()   # something else was selected meanwhile
                cyc = None
            else:
                cyc["order"] = order
                cyc["index"] = order.index(self.current_id())
        if cyc is None:
            order = self._recent_order()
            if len(order) < 2 and self.current_id() in order or not order:
                raise ModelError("No other tab of this space is awake.")
            cyc = self._recent = {
                "order": order,
                "index": 0 if self.current_id() in order else None,
                "saved": {t: self.store.tabs[t].last_accessed for t in order}}
            self._watch_ctrl(True)
        order = cyc["order"]
        if cyc["index"] is None:   # nothing selected (the empty page): the last used first
            index = 0 if step > 0 else len(order) - 1
        else:
            index = (cyc["index"] + step) % len(order)
        cyc["index"] = index
        self._recent_idle.start()
        self.select(order[index])

    def _commit_recent(self):
        """Ctrl let go: the tab shown is the one used last; the tabs passed
        on the way get their places back."""
        cyc, self._recent = self._recent, None
        if cyc is None:
            return
        self._watch_ctrl(False)
        self._recent_idle.stop()
        final = self.current_id()
        for tab_id, when in cyc["saved"].items():
            rec = self.store.tabs.get(tab_id)
            if rec is not None and tab_id != final:
                rec.last_accessed = when
        if final in self.store.tabs:
            self.store.tabs[final].last_accessed = model.now_ms()
        self.save_soon(slow=True)

    def _watch_ctrl(self, on):
        """Watch the keyboard for Ctrl let go while Ctrl+Tab goes through the
        tabs (only then: every event of qutebrowser passes the watch)."""
        app = qb.application()
        if on and self._ctrl_watch is None:
            self._ctrl_watch = _CtrlWatch(self._commit_recent)
            app.installEventFilter(self._ctrl_watch)
        elif not on and self._ctrl_watch is not None:
            app.removeEventFilter(self._ctrl_watch)
            self._ctrl_watch.deleteLater()
            self._ctrl_watch = None

    def close(self, tab_id):
        """Close a tab from the sidebar: pinned ones are unloaded, as in Zen."""
        rec = self.store.tab(tab_id)
        if rec.pinned or rec.essential:
            self.unload(tab_id, reset=True)
            return
        tab = self.objs.get(tab_id)
        if tab is not None and qb.index(self.tb, tab) >= 0:
            self.tb.close_tab(tab)
            return
        self._drop_object(tab_id)
        self.store.remove_tab(tab_id)
        self._after_change()

    def unload(self, tab_id, reset=False):
        """Free a tab's page (it stays in the sidebar); reset: back to its pin."""
        rec = self.store.tab(tab_id)
        tab = self.objs.get(tab_id)
        if not reset:
            self._capture(tab_id)
        elif rec.pin_initial:
            rec.set_location(rec.pin_initial["url"],
                             rec.pin_initial.get("title") or "")
        if tab is not None:
            if qb.current(self.tb) is tab:
                self._leave(tab)
            self._forget(tab_id)
            qb.destroy(self.tb, tab)
        self._after_change()

    def _drop_object(self, tab_id, skip=()):
        """Close a tab's page for good (the record goes, or stays asleep);
        the tab shown makes way first, not for one of skip (going too)."""
        tab = self.objs.get(tab_id)
        if tab is not None and qb.current(self.tb) is tab:
            self._leave(tab, skip=set(skip) | {tab_id})
        tab = self._forget(tab_id)
        if tab is not None:
            qb.destroy(self.tb, tab)

    def toggle_pin(self, tab_id):
        self._capture(tab_id)
        rec = self.store.tab(tab_id)
        if rec.pinned or rec.essential:
            self.store.unpin(tab_id)
        else:
            self.store.pin(tab_id)
        self._after_change()

    def set_essential(self, tab_id, on):
        self._capture(tab_id)
        self.store.set_essential(tab_id, on)
        self._after_change()

    def move_item(self, item_id, where, before=None, after=None, index=None):
        if item_id in self.store.tabs:
            self._capture(item_id)   # a tab pinned now keeps the page it is on
        self.store.move(item_id, where, before=before, after=after, index=index)
        self._after_change()

    def to_folder(self, tab_id, path):
        """Pin a tab into a folder path of its space ("" or "/": no folder)."""
        self._capture(tab_id)
        rec = self.store.tab(tab_id)
        space = self.store.active if rec.essential else rec.space
        if path.strip().strip("/"):
            folder = self.store.ensure_folder_path(space, path)
            self.store.move(tab_id, model.folder_of(folder.id))
        else:
            self.store.move(tab_id, model.pinned_of(space))
        self._after_change()

    def to_space_by(self, item_id, step, follow=True):
        """Move a tab or folder to the next (step 1) or previous (-1) space."""
        if len(self.store.spaces) < 2:
            raise ModelError("There is no other space to move it to.")
        self.to_space(item_id, self.space_by(step).uuid, follow=follow)

    def step_tab(self, tab_id, up):
        """One row up or down the sidebar (Store.step): from the top normal
        tab into the pinned ones, through folders, and back down."""
        self._capture(tab_id)   # a tab pinned now keeps the page it is on
        if not self.store.step(tab_id, up):
            return False
        self._after_change()
        return True

    def to_space(self, item_id, uuid, follow=False):
        self.store.move_to_space(item_id, uuid)
        if follow:
            self.switch(uuid, select=item_id if item_id in self.store.tabs
                        else None)
        else:
            self._after_change()

    # --- temporary containers ---------------------------------------------------

    def new_temporary(self):
        """A temporary container no tab and no profile has: the lowest number."""
        used = self.store.temporary_in_use() | {
            -c for c in self.app.profiles.ids() if c < 0} | \
            self.app.routes.reserved()
        number = 1
        while number in used:
            number += 1
        return -number

    def resolve_container(self, container):
        """A container id from a choice: NEW_TEMPORARY, or none (0: no tab
        runs without a container), makes a temporary one."""
        if container == model.NEW_TEMPORARY or not container:
            return self.new_temporary()
        return container

    def space_container(self):
        """The container a new tab of the space shown opens in: the space's,
        or (none, or temporary ones) a new temporary container."""
        space = self.store.active_space
        if space.container and not space.temporary:
            return space.container
        return self.new_temporary()

    def link_container(self, parent):
        """The container a tab opened from a page (a link, a hint, a clone)
        goes in: the space's, whatever the page's is. In a space with
        temporary containers, a page in one keeps the tabs it opens in it
        (its logins with them); another page's tabs get a new one."""
        if self.app.routes.of(parent):
            return parent    # a VPN or Tor tab's links go its way too
        space = self.store.active_space
        if space.container and not space.temporary:
            return space.container
        return parent if parent < 0 else self.new_temporary()

    def open_in_container(self, text, container, background=False):
        """A new tab with an address or a search, in a container (0 or
        NEW_TEMPORARY: a new temporary one)."""
        url = qb.fuzzy_url(text) if text.strip() else qb.conf().url.default_page
        container = self.resolve_container(container)
        with qb.opening(container):
            self.tb.tabopen(url, background=background, related=False)

    def set_container(self, tab_id, container, rekey=True):
        """Reopen a tab in another container (its page can't change profile).

        While it syncs with Zen, the tab gets a new id (rekey): Zen can't
        move a tab to another container, so there it is a new tab in that
        container, as when Firefox reopens a tab in a container."""
        rec = self.store.tab(tab_id)
        container = self.resolve_container(container)
        if rec.container == container:
            return
        if rekey and self.sync is not None and self.sync.active():
            new_id = model.new_tab_id()
            self._rekey(tab_id, new_id)
            tab_id = new_id
        was_current = self.current_id() == tab_id
        self._capture(tab_id)
        if rec.route:
            qb.info(f"This tab no longer goes through {route.describe(rec.route)}: "
                    "that was its old container's way.")
            rec.route = None
        rec.container = container
        self._reopen(tab_id, was_current)

    def _rekey(self, tab_id, new_id):
        self.store.rekey_tab(tab_id, new_id)
        tab = self.objs.pop(tab_id, None)
        if tab is not None:
            self.objs[new_id] = tab
            self.ids[id(tab)] = new_id
        if tab_id in self.pending:
            self.pending.discard(tab_id)
            self.pending.add(new_id)
        if tab_id in self._rehome:
            self._rehome[new_id] = self._rehome.pop(tab_id)

    def _reopen(self, tab_id, was_current):
        """Make a tab's page again (in its record's container now)."""
        tab = self.objs.get(tab_id)
        if tab is not None:
            self._forget(tab_id)
            at = qb.index(self.tb, tab)
            if at >= 0:
                new = self._make_pending(tab_id, at)
                if qb.current(self.tb) is tab:
                    # Shown before the old one goes: no other tab shows
                    # (and loads) meanwhile.
                    qb.set_current(self.tb, new)
            qb.destroy(self.tb, tab)
        self._reconcile(select=tab_id if was_current else None)
        self.save_soon()

    def rename_tab(self, tab_id, label):
        rec = self.store.tab(tab_id)
        rec.static_label = (label or "").strip() or None
        tab = self.objs.get(tab_id)
        if tab is not None:
            qb.set_title(self.tb, tab, self.title(tab_id))
        self.changed.emit()
        self.save_soon()

    def reset_pin(self, tab_id):
        """Take a pinned tab back to the page it was pinned on."""
        rec = self.store.tab(tab_id)
        if not rec.pin_initial:
            raise ModelError("This tab has no pinned page to go back to.")
        rec.set_location(rec.pin_initial["url"],
                         rec.pin_initial.get("title") or "")
        tab = self.objs.get(tab_id)
        if tab is not None and tab_id not in self.pending:
            qb.load_tab(tab, model.qb_from_entries(rec.entries, rec.index,
                                                   pinned=True))
        self.changed.emit()
        self.save_soon()

    def replace_pin(self, tab_id):
        """Make the page a pinned tab is on now its pinned page."""
        rec = self.store.tab(tab_id)
        if not (rec.pinned or rec.essential):
            raise ModelError("Only pinned tabs have a pinned page.")
        self._capture(tab_id)
        rec.pin_initial = {"url": rec.url, "title": rec.entry.get("title")
                           or rec.url}
        self.changed.emit()
        self.save_soon()

    # --- folders ----------------------------------------------------------------------

    def new_folder(self, name, parent=None, with_tab=None):
        folder = self.store.add_folder(self.store.active, name, parent=parent)
        if with_tab is not None:
            self.store.move(with_tab, model.folder_of(folder.id))
        self._after_change()
        return folder

    def edit_folder(self, folder_id, name=None, icon=None):
        folder = self.store.folder(folder_id)
        if name is not None:
            folder.name = name.strip() or folder.name
        if icon is not None:
            folder.icon = icon.strip() or None
        self.changed.emit()
        self.save_soon()

    def toggle_folder(self, folder_id, collapsed=None):
        folder = self.store.folder(folder_id)
        folder.collapsed = (not folder.collapsed) if collapsed is None \
            else collapsed
        self._after_change()

    def toggle_pins(self, uuid=None):
        """Show or hide a space's pinned tabs (Zen's chevron on the space's
        name); the selected one stays shown."""
        space = self.store.space(uuid or self.store.active)
        space.collapsed_pins = not space.collapsed_pins
        self._after_change()

    def collapse_all(self):
        self.store.collapse_all(self.store.active)
        self._after_change()

    def unpack_folder(self, folder_id):
        self.store.remove_folder(folder_id, keep_items=True)
        self._after_change()

    def delete_folder(self, folder_id):
        going = self.store.folder_tabs(folder_id)
        for tab_id in going:
            self._drop_object(tab_id, skip=going)
        self.store.remove_folder(folder_id, keep_items=False)
        self._after_change()

    # --- containers ---------------------------------------------------------------

    # Container changes are saved at once: the container picker
    # (containers-script.nix) reads them from the file.

    def new_container(self, name, color="blue", icon="fingerprint"):
        identity = self.store.add_container(name, color, icon)
        self.changed.emit()
        self.save_now()
        return identity

    def rename_container(self, container, name):
        identity = self.store.container(container)
        if identity is not None and identity.get("temporary"):
            raise ModelError("A temporary container is named by its number.")
        if identity is None:
            raise ModelError("There is no such container.")
        name = (name or "").strip()
        if not name:
            raise ModelError("Give the container a name.")
        identity["name"] = name
        self.changed.emit()
        self.save_now()

    def delete_container(self, container, wipe=False):
        for tab_id in self.store.remove_container(container):
            self.store.tabs[tab_id].container = container
            # The same tabs, in temporary containers (Zen has them in none).
            self.set_container(tab_id, 0, rekey=False)
        if wipe:
            self.store.ui.setdefault("wipeContainers", []).append(container)
        self._after_change()
        self.save_now()

    # --- VPN and Tor -------------------------------------------------------------------

    def _claim_routes(self):
        """The saved tabs with a way of their own get it back before they
        open: each in a temporary container that has it (never one shared
        with a tab without that way)."""
        routes = self.app.routes
        if not routes.enabled:
            return
        recs = sorted(self.store.tabs.values(), key=lambda r: r.id)
        for rec in recs:
            if not rec.route:
                continue
            if rec.container >= 0 or routes.of(rec.container) not in (None, rec.route):
                rec.container = self.new_temporary()
            routes.claim(rec.container, rec.route)
        for rec in recs:
            if not rec.route and routes.of(rec.container):
                rec.container = self.new_temporary()

    def _update_wanted(self):
        """Tell the proxy the ways the loaded tabs go (it starts them)."""
        routes = self.app.routes
        if not routes.enabled or self._detached:
            return
        wanted = set()
        for tab_id in self.objs:
            rec = self.store.tabs.get(tab_id)
            if rec is not None and rec.route and tab_id not in self.pending:
                wanted.add(rec.route)
        routes.write_state(wanted)
        self.app.watch_routes()

    def route_info(self, tab_id):
        """How a tab goes out, for the sidebar: None when direct, else a dict
        (way, kind, own: its own or all's, state, error, progress)."""
        routes = self.app.routes
        rec = self.store.tabs.get(tab_id)
        if not routes.enabled or rec is None:
            return None
        way = rec.route or routes.all
        if way == route.DIRECT:
            return None
        state, error, progress = routes.state(way)
        return {"way": way, "kind": route.kind(way), "own": bool(rec.route),
                "state": state, "error": error, "progress": progress}

    def _way(self, text):
        try:
            way = route.parse(text)
            if way != route.DIRECT:
                self.app.routes.check(way)
            elif not self.app.routes.enabled:
                self.app.routes.check(way)
        except route.RouteError as e:
            raise ModelError(str(e)) from None
        return way

    def set_route(self, tab_id, text):
        """Send a tab through a VPN, Tor or custom DNS (tor, vpn:NAME, dns), or direct (off):
        it opens again in a temporary container that goes that way."""
        way = self._way(text)
        routes = self.app.routes
        rec = self.store.tab(tab_id)
        if way == (rec.route or route.DIRECT):
            raise ModelError("This tab goes " + (
                f"through {route.describe(way)}" if way != route.DIRECT
                else "direct") + " already.")
        was_current = self.current_id() == tab_id
        self._capture(tab_id)
        if way == route.DIRECT:
            rec.route = None
            rec.container = self.space_container()
        else:
            container = self.new_temporary()
            routes.claim(container, way)
            rec.container = container
            rec.route = way
        # Its new page makes its profile, which gets the way's settings
        # (App._profile_made); the old one goes with the old page.
        self._reopen(tab_id, was_current)
        self._update_wanted()
        return way

    def set_route_all(self, text, only=None):
        """Send all of qutebrowser through a VPN, Tor or custom DNS, or direct (off);
        only: "vpn", "tor" or "dns", off only when that is on."""
        way = self._way(text)
        routes = self.app.routes
        if only and way == route.DIRECT and route.kind(routes.all) != only:
            what = {"tor": "Tor", "dns": "Custom DNS"}.get(only, "A VPN")
            raise ModelError(f"{what} is not on for all "
                             f"of qutebrowser (it goes {route.describe(routes.all)}).")
        if way == routes.all:
            raise ModelError("All of qutebrowser goes " + (
                f"through {route.describe(way)}" if way != route.DIRECT
                else "direct") + " already.")
        try:
            routes.set_all(way)
        except OSError as e:
            raise ModelError(f"The way could not be saved: {e}") from None
        qb.publish_route_all(way)
        self.app.enforce_routes()
        self.app.watch_routes()
        self.changed.emit()
        return way

    def route_summary(self):
        """Where everything goes, in words (:ws-route without a way)."""
        routes = self.app.routes
        parts = [f"qutebrowser: {route.describe(routes.all)}"]
        counts = {}
        for rec in self.store.tabs.values():
            if rec.route:
                counts[rec.route] = counts.get(rec.route, 0) + 1
        for way, count in sorted(counts.items()):
            parts.append(f"{count} tab{'s' if count != 1 else ''} through "
                         f"{route.describe(way)}")
        for way in sorted(set(counts) | ({routes.all} - {route.DIRECT})):
            if way == route.DNS:
                count = route.hosts_entries(routes.hosts_file)
                parts.append(f"{route.short(way)}: {count} name{'s' if count != 1 else ''}")
                continue
            state, error, progress = routes.state(way)
            text = {"up": "connected", "starting": "connecting",
                    "failed": f"failed ({error})", "stopped": "not started"}.get(state, state)
            if way == route.TOR and state == "starting" and progress:
                text += f" {progress}%"
            parts.append(f"{route.short(way)}: {text}")
        return "; ".join(parts) + "."

    # --- Zen ---------------------------------------------------------------------------

    def import_zen(self, which=None):
        profile = zen.find_profile(which)
        sidebar_data, containers = zen.read_profile(profile)
        before = set(self.store.tabs)
        counts = zen.merge(self.store, sidebar_data, containers)
        gone = before - set(self.store.tabs)
        for tab_id in gone:
            self._drop_object(tab_id, skip=gone)
        self.switch(self.store.active)
        self.save_now()
        return profile, counts
