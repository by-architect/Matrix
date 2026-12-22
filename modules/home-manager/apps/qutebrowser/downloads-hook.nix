# downloads-hook — the part of qutebrowser's config.py that hands its
# downloads to fct (aria2c), as Zen's fct add-on does.
#
# Returns Python text; default.nix adds it to config.py
# (programs.qutebrowser.extraConfig). How it works:
#   1. qutebrowser's two download managers are wrapped: the QtWebEngine one
#      (links, a site's own downloads) and the QtNetwork one (`:download
#      <address>`, the download hints ;d).
#   2. A download fct can do is stopped before qutebrowser starts it, and its
#      address, the file name, the page it came from, the user agent and the
#      site's cookies (the login, HttpOnly ones too) go to matrix-download in
#      a file of this user's in memory (0600). The cookies: those the
#      profile's cookie store reports from the moment the profile is made
#      (QtWebEngine reports no cookie it had before: its loadAllCookies
#      reports nothing), and, for a profile kept on disk, its Cookies
#      database (QtWebEngine writes it unencrypted; it is half a minute
#      behind at most, which the store's reports make up for). matrix-download asks where to save it in the path picker and
#      hands it to fct-browser-host, as the add-on does; fct-download then
#      runs aria2c, with live progress in `fct status` and the bar.
#   3. Left to qutebrowser, as the add-on leaves them to Zen: downloads while
#      it is off (`matrix-download off`), from a tab that goes through a VPN,
#      Tor or custom DNS (routes/, its own way or all of qutebrowser's: aria2c
#      would go around it), private windows, addresses aria2c
#      cannot fetch (blob:, data:, file:), "save page", pages (text/html),
#      PDFs it shows itself, answers to a form (aria2c cannot send the form
#      again), downloads with a target of their own (the adblock lists, user
#      scripts' @require files, `:download <address> <file>`), and one
#      started again within 10 minutes of being handed over (matrix-download
#      marks those; aria2c probably failed on it). A tab of the workspaces'
#      temporary containers (every tab of a space without a container of its
#      own) is a normal tab, though its profile is kept in memory only: its
#      downloads go to fct, with its own cookies.
# qutebrowser reads config.py before it has made its download managers, and
# drops what config.py imported, so they are wrapped when the first window is
# made (or at once, on :config-source). Written without the two sequences a
# Nix '' string treats specially, so nothing here is escaped.
#
# program: matrix-download's path.
{ program }:

''
# Matrix downloads (modules/home-manager/apps/qutebrowser/downloads-hook.nix):
# downloads go to fct (aria2c), and where to save them is asked in the path picker.
def _matrix_downloads():
    import hashlib
    import json
    import os
    import re
    import secrets
    import sqlite3
    import sys
    import time
    import urllib.parse
    from qutebrowser.mainwindow import mainwindow
    from qutebrowser.misc import objects
    from qutebrowser.utils import log, message, objreg

    program = "${program}"
    state = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "matrix-download")
    jars = {}     # cookie store -> {(domain, path, name): (domain, path, name, value, secure, expires)}
    posted = {}   # address -> when a form was sent to it

    def runtime(*parts):
        path = os.path.join(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}", "matrix-download", *parts)
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        return path

    def workspaces():
        """The workspaces plugin's hooks (its containers and their ways out), or None."""
        return getattr(getattr(objects, "_matrix_workspaces", None), "hooks", None)

    def way_of(profile):
        """The way out a profile's pages go (routes/): "direct", or a VPN, Tor or custom DNS."""
        hooks = workspaces()
        if hooks is None or profile is None:
            return getattr(objects, "matrix_route_all", "direct")
        try:
            return hooks.way_of_profile(profile)
        except Exception:
            log.misc.exception("matrix downloads: could not tell a tab's way out")
            return "unknown"

    def private(profile):
        """A private window's profile: qutebrowser's own private one, or another kept in memory that
        is no workspace container (a temporary container's tabs are normal ones)."""
        from qutebrowser.browser.webengine import webenginesettings
        if profile is webenginesettings.private_profile:
            return True
        if not profile.isOffTheRecord():
            return False
        hooks = workspaces()
        try:
            return hooks is None or not hooks.container_of_profile(profile)
        except Exception:
            return True

    def enabled(profile):
        """aria2c may take this profile's downloads: fct is on, and its pages go direct. Through a
        VPN, Tor or custom DNS (routes/) aria2c would go around it, so qutebrowser keeps the
        download (it goes that way)."""
        if os.path.exists(os.path.join(state, "off")):
            return False
        return way_of(profile) == "direct"

    def handed_again(text):
        """Started again within 10 minutes of being handed over: once, it stays with qutebrowser."""
        mark = runtime("handed", hashlib.sha256(text.encode()).hexdigest())
        try:
            fresh = time.time() - os.path.getmtime(mark) < 600
        except OSError:
            return False
        os.remove(mark)
        return fresh

    def from_form(text):
        now = time.monotonic()
        for address in [a for a, at in posted.items() if now - at > 120]:
            del posted[address]
        return text in posted

    def watch(store):
        """The cookies a profile's store reports from now on, kept up to date (watched from the
        moment the profile is made: QtWebEngine reports none it had before)."""
        if store in jars:
            return jars[store]
        jar = {}
        jars[store] = jar

        def added(cookie):
            name = bytes(cookie.name()).decode("utf-8", "replace")
            expires = None if cookie.isSessionCookie() else int(cookie.expirationDate().toSecsSinceEpoch())
            row = (cookie.domain().lower(), cookie.path() or "/", name,
                   bytes(cookie.value()).decode("utf-8", "replace"), cookie.isSecure(), expires)
            jar[row[:3]] = row

        # Only added ones: QtWebEngine reports a cookie set again (a site's HttpOnly login, sent with each
        # answer) as removed, with no new one after, so a removal is no sign it is gone. An expired one is
        # left out by its date.
        store.cookieAdded.connect(added)
        # A temporary container's profile goes with its last tab: its cookies go from here too.
        store.destroyed.connect(lambda *_: jars.pop(store, None))
        return jar

    def disk_cookies(profile):
        """The cookies a profile keeps on disk, from its Cookies database (QtWebEngine writes the
        values unencrypted), as rows like the jar's; none for a profile kept in memory."""
        if profile.isOffTheRecord() or not profile.persistentStoragePath():
            return []
        path = os.path.join(profile.persistentStoragePath(), "Cookies")
        if not os.path.isfile(path):
            return []
        try:
            # Read as it is on disk, without waiting for (or taking) QtWebEngine's lock.
            db = sqlite3.connect(f"file:{urllib.parse.quote(path)}?mode=ro&immutable=1", uri=True)
            try:
                db.row_factory = sqlite3.Row
                found = db.execute("SELECT * FROM cookies").fetchall()
            finally:
                db.close()
        except sqlite3.Error as e:
            log.misc.warning(f"matrix downloads: could not read the cookies of {path}: {e}")
            return []
        rows = []
        for row in found:
            keys = row.keys()
            if "top_frame_site_key" in keys and row["top_frame_site_key"]:
                continue   # a partitioned cookie: only for frames inside another site
            value = row["value"]
            if not isinstance(value, str) or (not value and "encrypted_value" in keys and row["encrypted_value"]):
                continue   # locked (a QtWebEngine that encrypts): unreadable here
            expires = None
            if row["has_expires"] and row["expires_utc"]:
                # Chromium counts microseconds from 1601-01-01.
                expires = int(row["expires_utc"] / 1000000 - 11644473600)
            rows.append((row["host_key"].lower(), row["path"] or "/", row["name"], value,
                         bool(row["is_secure"]), expires))
        return rows

    def cookie_text(profile, url):
        """The cookies the site would get for this address, as a Netscape cookie file (aria2c's
        --load-cookies): the profile's on disk, then what its store reported since (newer). One
        that lasts the session gets a day: the file is deleted after."""
        merged = {}
        for row in disk_cookies(profile) + list(jars.get(profile.cookieStore(), {}).values()):
            merged[row[:3]] = row
        host = url.host().lower()
        path = url.path() or "/"
        https = url.scheme().lower() == "https"
        now = int(time.time())
        lines = []
        for domain, where, name, value, secure, expires in merged.values():
            everywhere = domain.startswith(".")
            if not (host == domain.lstrip(".") or (everywhere and host.endswith(domain))):
                continue
            if secure and not https or not path.startswith(where):
                continue
            if expires is None:
                expires = now + 86400
            elif expires < now:
                continue
            if re.search(r"[\t\r\n]", name + value + domain + where):
                continue
            lines.append("\t".join([domain, "TRUE" if everywhere else "FALSE", where,
                                    "TRUE" if secure else "FALSE", str(expires), name, value]))
        return "\n".join(lines)

    def hand_over(url, name, referrer, user_agent, profile, prompt):
        """matrix-download takes it from here (it asks where, then fct-download runs aria2c)."""
        from qutebrowser.browser import downloads
        from qutebrowser.qt.core import QProcess
        request = {"url": url.toString(), "name": name, "referrer": referrer, "userAgent": user_agent,
                   "cookies": cookie_text(profile, url), "prompt": bool(prompt), "directory": downloads.download_dir()}
        path = runtime("requests", secrets.token_hex(8) + ".json")
        out = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(out, "w") as f:
            json.dump(request, f)
        QProcess.startDetached(program, [path])
        message.info(f"Download {name}: " + ("where to save it?" if prompt else "aria2c has it (fct status)"))

    def take_webengine(manager, item):
        from qutebrowser.browser import pdfjs
        from qutebrowser.config import config
        from qutebrowser.utils import urlutils
        url = item.url()
        if url.scheme().lower() not in ("http", "https", "ftp"):
            return False
        if item.isSavePageDownload() or getattr(manager, "_mhtml_target", None) is not None:
            return False
        if re.match(r"(text/html|application/xhtml\+xml)\b", item.mimeType() or "", re.IGNORECASE):
            return False
        page = item.page()
        profile = page.profile() if page is not None else None
        if profile is None or private(profile) or not enabled(profile):
            return False
        if pdfjs.should_use_pdfjs(item.mimeType(), url):
            return False
        text = url.toString()
        if from_form(text) or handed_again(text):
            return False
        item.cancel()
        name = item.downloadFileName() or urlutils.filename_from_url(url, fallback="download")
        hand_over(url, name, page.url().toString(), profile.httpUserAgent(), profile,
                  config.val.downloads.location.prompt)
        return True

    def take_qtnetwork(url, kwargs):
        from qutebrowser.browser.webengine import webenginesettings
        from qutebrowser.config import config, websettings
        from qutebrowser.utils import urlutils
        if kwargs.get("target") is not None:
            return False
        if url.scheme().lower() not in ("http", "https", "ftp") or config.val.content.private_browsing:
            return False
        window = objreg.last_focused_window()
        if window is None or getattr(window, "is_private", False) or webenginesettings.default_profile is None:
            return False
        tab = window.tabbed_browser.widget.currentWidget()
        # The current tab's profile: its cookies, and its way out (a tab with its own VPN, Tor or
        # custom DNS keeps the download; the workspaces have its page download it, that way).
        profile = webenginesettings.default_profile
        try:
            profile = tab._widget.page().profile()
        except Exception:
            pass
        if private(profile) or not enabled(profile):
            return False
        text = url.toString()
        if handed_again(text):
            return False
        prompt = kwargs.get("prompt_download_directory")
        hand_over(url, urlutils.filename_from_url(url, fallback="download"), tab.url().toString() if tab else "",
                  websettings.user_agent(url), profile, config.val.downloads.location.prompt if prompt is None else prompt)
        return True

    def install():
        if getattr(objects, "matrix_downloads_installed", False):
            return
        from qutebrowser.browser import qtnetworkdownloads
        from qutebrowser.browser.webengine import webenginedownloads, webenginesettings, webview
        from qutebrowser.qt.core import Qt
        from qutebrowser.utils import usertypes

        forms = (usertypes.NavigationRequest.Type.form_submitted, usertypes.NavigationRequest.Type.form_resubmitted)

        def remember_form(navigation):
            if navigation.navigation_type in forms:
                posted[navigation.url.toString()] = time.monotonic()

        original_page_init = webview.WebEnginePage.__init__

        def page_init(self, *args, **kwargs):
            original_page_init(self, *args, **kwargs)
            self.navigation_request.connect(remember_form)

        webview.WebEnginePage.__init__ = page_init

        original_handle = webenginedownloads.DownloadManager.handle_download

        def handle_download(self, item):
            try:
                if take_webengine(self, item):
                    return None
            except Exception:
                log.misc.exception("matrix downloads: could not hand a download to fct")
            return original_handle(self, item)

        webenginedownloads.DownloadManager.handle_download = handle_download

        original_install = webenginedownloads.DownloadManager.install

        def install_profile(self, profile):
            # A profile made from now on (a workspace's container) gets this handle_download, and its
            # cookies are watched from its first one.
            original_install(self, profile)
            try:
                watch(profile.cookieStore())
            except Exception:
                log.misc.exception("matrix downloads: could not watch a profile's cookies")

        webenginedownloads.DownloadManager.install = install_profile
        # The profiles made already were given the old one.
        manager = webenginesettings._download_manager
        made = [webenginesettings.default_profile, webenginesettings.private_profile]
        hooks = workspaces()
        if hooks is not None:
            try:
                made += list(hooks.container_profiles())
            except Exception:
                log.misc.exception("matrix downloads: could not list the workspaces' containers")
        for profile in made:
            if profile is None or manager is None:
                continue
            try:
                profile.downloadRequested.disconnect(original_handle.__get__(manager))
            except TypeError:
                pass
            profile.downloadRequested.connect(manager.handle_download, Qt.ConnectionType.DirectConnection)
            watch(profile.cookieStore())

        original_get = qtnetworkdownloads.DownloadManager.get

        def get(self, url, *args, **kwargs):
            try:
                if not args and take_qtnetwork(url, kwargs):
                    return None
            except Exception:
                log.misc.exception("matrix downloads: could not hand a download to fct")
            return original_get(self, url, *args, **kwargs)

        qtnetworkdownloads.DownloadManager.get = get
        objects.matrix_downloads_installed = True

    if "qutebrowser.browser.webengine.webenginedownloads" in sys.modules:
        install()
    elif not getattr(objects, "matrix_downloads_waiting", False):
        original_init = mainwindow.MainWindow.__init__

        def init(self, *args, **kwargs):
            install()
            original_init(self, *args, **kwargs)

        mainwindow.MainWindow.__init__ = init
        objects.matrix_downloads_waiting = True


_matrix_downloads()
''
