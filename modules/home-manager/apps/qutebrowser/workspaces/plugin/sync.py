"""Sync with Zen: the workspaces' spaces shared with Zen, through Mozilla's
Firefox Sync, as Zen's own Spaces engine shares them between Zens.

zen_sync.py says what the records are and how they go in and out of the
store; the helper matrix-zen-sync (../zensync/zensync.py) does the network
part, in its own process, so nothing here waits on the network.

How it runs:
  1. :ws-sync-login asks the helper for Mozilla's sign-in address and shows
     it in a private window; when the page goes on to its success address,
     the code in it goes to the helper, which keeps the sign-in (its state
     folder: <data>/zen-sync, readable by the user only).
  2. Then it asks once to send these spaces and tabs to the account: yes
     joins "qutebrowser" (zen_sync.join: the account gets exactly what is
     here, nothing here changes; also gone there: what the Zen profile on
     this computer has that isn't here). :ws-sync-join merge or zen joins
     the other ways. The workspaces file is copied first.
  3. Then a sync runs at start, every few minutes, and a little after each
     change that alters a record: the helper fetches what changed on the
     server since the last sync, that goes in (incoming wins, as in Zen),
     and what now differs here goes up. One sync at a time; a change during
     one starts another after it; the server's backoff is kept.
  4. The sync's own state (what the server holds, held records, the
     containers' sync ids) is <data>/zen-sync/state.json.
"""

import json
import os
import time
import urllib.parse

from qutebrowser.qt.core import QObject, QProcess, QTimer, pyqtSignal

from . import model, qb, zen, zen_sync

DEFAULTS = {"helper": None, "interval": 300, "normal_tabs": True,
            "zen_profile": None, "auth_url": None, "content_url": None,
            "token_url": None, "profile_url": None}
DEBOUNCE_MS = 10000
HELPER_TIMEOUT_MS = 120000
STATE_FILE = "state.json"


class Host(zen_sync.Host):

    """zen_sync's window part, done by the manager."""

    def __init__(self, manager):
        self.man = manager

    def tab_state(self, tab_id):
        return self.man.state(tab_id)

    def close_tab(self, tab_id):
        self.man.drop_tab(tab_id)

    def delete_folder(self, folder_id):
        self.man.drop_folder(folder_id)

    def delete_space(self, uuid, ask=True):
        man = self.man
        if not ask:
            man.delete_space(uuid)
            return
        name = man.store.space(uuid).name

        def yes():
            if any(s.uuid == uuid for s in man.store.spaces) \
                    and len(man.store.spaces) > 1:
                man.delete_space(uuid)
        qb.confirm(f"Zen deleted the space {name!r} on another device: "
                   "delete it here too?", yes,
                   text="No keeps it, and the next sync gives it back to Zen.")

    def delete_container(self, container):
        self.man.delete_container(container)

    def retargeted(self, tab_id):
        self.man.tab_changed.emit(tab_id)


class ZenSync(QObject):

    """The sync of one window's workspaces with Zen."""

    status_changed = pyqtSignal()

    def __init__(self, manager, options):
        super().__init__(manager)
        self.man = manager
        self.options = dict(DEFAULTS, **(options or {}))
        self.folder = os.path.join(qb.data_dir(), "zen-sync")
        self.state = zen_sync.State(self._read_state())
        self.signed_in = None          # unknown until the helper says
        self.email = None
        self.status = "idle"           # idle, syncing, ok, error
        self.error = None
        self.counts = (0, 0)           # (in, out) of the last sync
        self.applying = False
        self._proc = None              # the helper running, if one is
        self._busy = False             # a sync is under way
        self._again = False
        self._manual = False
        self._backoff_until = 0.0
        self._shown_error = None
        self._login = None             # (window, tab) of a sign-in
        self._elsewhere = set()        # a Zen profile's ids, while joining
        normal = bool(self.options["normal_tabs"])
        if self.state.normal_tabs is not None and self.state.normal_tabs != normal:
            # What counts as a record changed: read the server again.
            self.state.forget_server()
        self.state.normal_tabs = normal
        self._debounce = QTimer(self)
        self._debounce.setSingleShot(True)
        self._debounce.setInterval(DEBOUNCE_MS)
        self._debounce.timeout.connect(self._changed_due)
        self._ticker = QTimer(self)
        self._ticker.setInterval(max(60, int(self.options["interval"])) * 1000)
        self._ticker.timeout.connect(lambda: self.sync())
        self._ticker.start()
        QTimer.singleShot(2000, self._check_status)

    # --- state ----------------------------------------------------------------------

    def _state_path(self):
        return os.path.join(self.folder, STATE_FILE)

    def _read_state(self):
        try:
            with open(self._state_path(), encoding="utf-8") as f:
                return json.load(f)
        except (OSError, ValueError):
            return None

    def _save_state(self):
        os.makedirs(self.folder, mode=0o700, exist_ok=True)
        tmp = self._state_path() + ".new"
        with open(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600),
                  "w", encoding="utf-8") as f:
            json.dump(self.state.to_json(), f)
        os.replace(tmp, self._state_path())

    def active(self):
        """Signed in and joined: it syncs."""
        return bool(self.signed_in and self.state.joined)

    def normal_tabs(self):
        return bool(self.options["normal_tabs"])

    def describe(self):
        """One line for the menu and :ws-sync."""
        if self.signed_in is None:
            return "Sync with Zen: checking the sign-in…"
        if not self.signed_in:
            return "Sync with Zen: not signed in (:ws-sync-login)"
        who = self.email or "the Mozilla account"
        if not self.state.joined:
            return f"Sync with Zen: signed in as {who}, not joined yet " \
                   "(:ws-sync-join)"
        if self.status == "syncing":
            return f"Sync with Zen ({who}): syncing…"
        if self.status == "error":
            return f"Sync with Zen ({who}) failed: {self.error}"
        when = self.state.last_sync
        if not when:
            return f"Sync with Zen ({who}): not synced yet"
        ago = max(0, int(time.time() - when))
        text = "just now" if ago < 60 else (
            f"{ago // 60} min ago" if ago < 3600 else f"{ago // 3600} h ago")
        return f"Sync with Zen ({who}): synced {text}"

    def _set_status(self, status, error=None):
        self.status, self.error = status, error
        self.status_changed.emit()

    def stop(self):
        self._ticker.stop()
        self._debounce.stop()
        if self._proc is not None:
            self._proc.kill()
        self._close_login()

    # --- the helper -------------------------------------------------------------------

    def _command(self):
        helper = self.options["helper"]
        args = list(helper) if isinstance(helper, (list, tuple)) else [helper]
        args += ["--state-dir", self.folder]
        for name, flag in (("auth_url", "--auth-url"),
                           ("content_url", "--content-url"),
                           ("token_url", "--token-url"),
                           ("profile_url", "--profile-url")):
            if self.options.get(name):
                args += [flag, self.options[name]]
        return args

    def _call(self, command, payload, done):
        """Run the helper; done(result) gets its JSON answer."""
        args = self._command() + [command]
        proc = QProcess(self)
        proc.setProgram(args[0])
        proc.setArguments(args[1:])
        killer = QTimer(proc)
        killer.setSingleShot(True)
        killer.setInterval(HELPER_TIMEOUT_MS)
        killer.timeout.connect(proc.kill)
        answered = []

        def finish(*_):
            if answered:
                return
            answered.append(True)
            killer.stop()
            out = bytes(proc.readAllStandardOutput()).decode("utf-8", "replace")
            err = bytes(proc.readAllStandardError()).decode("utf-8", "replace")
            try:
                result = json.loads(out.strip().splitlines()[-1])
            except (ValueError, IndexError):
                tail = err.strip().splitlines()[-1:] or ["no answer"]
                result = {"ok": False, "error": "internal",
                          "message": f"the sync helper broke: {tail[0]}"}
            if err.strip() and not result.get("ok"):
                qb.log_error(f"workspaces: zen sync helper: {err.strip()[-2000:]}")
            proc.deleteLater()
            if self._proc is proc:
                self._proc = None
            done(result)

        def failed(error):
            if error == QProcess.ProcessError.FailedToStart:
                answered.append(True)
                killer.stop()
                proc.deleteLater()
                if self._proc is proc:
                    self._proc = None
                done({"ok": False, "error": "internal",
                      "message": f"the sync helper didn't start: {args[0]}"})
        proc.finished.connect(finish)
        proc.errorOccurred.connect(failed)
        self._proc = proc
        proc.start()
        proc.write(json.dumps(payload).encode("utf-8"))
        proc.closeWriteChannel()
        killer.start()
        return proc

    # --- signing in -------------------------------------------------------------------------

    def _check_status(self):
        self._call("status", {}, self._got_status)

    def _got_status(self, result):
        if not result.get("ok"):
            self.signed_in = False
            self._fail(result)
            return
        self.signed_in = bool(result.get("signedIn"))
        self.email = result.get("email")
        self.status_changed.emit()
        if self.active():
            self.sync()

    def login(self):
        self._call("login-start", {}, self._login_started)

    def _login_started(self, result):
        if not result.get("ok"):
            self._fail(result, show=True)
            return
        self._close_login()
        try:
            win, tab = qb.open_private_window(result["url"])
        except Exception as e:  # noqa: BLE001 - shown to the user
            qb.error(f"Sync with Zen: the sign-in window didn't open: {e}")
            return
        self._login = (win, tab)
        qb.watch_navigation(tab, result["redirect"], self._login_redirect)
        qb.info("Sign in to your Mozilla account (the one Zen syncs with) in "
                "the new window.")

    def _login_redirect(self, url):
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)
        code = (query.get("code") or [None])[0]
        state = (query.get("state") or [None])[0]
        QTimer.singleShot(0, self._close_login)
        if not code:
            error = (query.get("error") or ["no code"])[0]
            qb.error(f"Sync with Zen: the sign-in ended without a code ({error}).")
            return
        self._call("login-finish", {"code": code, "state": state},
                   self._logged_in)

    def _close_login(self):
        login, self._login = self._login, None
        if login is not None:
            qb.close_window(login[0])

    def _logged_in(self, result):
        if not result.get("ok"):
            self._fail(result, show=True)
            return
        self.signed_in = True
        self.email = result.get("email")
        self._shown_error = None
        self.status_changed.emit()
        if self.state.joined:
            qb.info(f"Signed in to sync with Zen as "
                    f"{self.email or 'your Mozilla account'}.")
            self.sync(manual=True)
            return
        self.offer_join()

    def offer_join(self):
        """Ask to send these spaces and tabs to the account (the join most
        want: what is here goes there)."""
        who = self.email or "your Mozilla account"
        qb.confirm(
            f"Signed in as {who}. Send these spaces and tabs to the account? "
            "They replace what it has now.", lambda: self.join_safely(),
            text="Yes: the account (and every Zen syncing with it) gets "
                 "exactly what is here; nothing here changes. No: nothing "
                 "syncs yet (:ws-sync-join merge keeps both, :ws-sync-join "
                 "zen takes the account's).")

    def logout(self):
        self._debounce.stop()
        self._call("logout", {}, self._logged_out)

    def _logged_out(self, result):
        self.signed_in = False
        self.email = None
        self.state.forget_server()
        self.state.joined = False
        self._save_state()
        self._set_status("idle")
        qb.info("Signed out of the sync with Zen; the spaces here stay as "
                "they are.")

    # --- syncing -------------------------------------------------------------------------------

    def note_change(self):
        """Something in the store changed: a sync soon, if a record did."""
        if self.active() and not self.applying:
            self._debounce.start()

    def _changed_due(self):
        if not self.active() or self._busy:
            return
        self.man.capture_all()
        projected = zen_sync.project(self.man.store, self.state,
                                     self.normal_tabs())
        if zen_sync.outgoing(self.state, projected):
            self.sync()

    def sync(self, manual=False):
        """Sync now (or right after the one running)."""
        if not self.active():
            if manual:
                qb.info(self.describe())
            return
        if self._busy:
            self._again = True
            self._manual = self._manual or manual
            return
        if not manual and time.time() < self._backoff_until:
            return
        self._busy = True
        self._manual = manual
        self._set_status("syncing")
        self._call("fetch", {"since": self.state.last_modified}, self._fetched)

    def join_safely(self, mode="qutebrowser"):
        try:
            self.join(mode)
        except model.ModelError as e:
            qb.error(f"Sync with Zen: {e}")

    def join(self, mode="qutebrowser"):
        """Join Zen's sync once (zen_sync.join): qutebrowser (these spaces
        and tabs replace the account's), merge or zen. The workspaces file
        is copied first (workspaces-backup/before-sync-join-*.json)."""
        if mode not in zen_sync.JOIN_MODES:
            raise model.ModelError("Join with qutebrowser, merge or zen.")
        if not self.signed_in:
            raise model.ModelError("Sign in first: :ws-sync-login.")
        if self._busy:
            raise model.ModelError("A sync is running: try again in a moment.")
        self.man.save_now(wait=True)
        try:
            self.man.app.file.keep_copy(
                time.strftime("before-sync-join-%Y-%m-%d-%H%M%S.json"))
        except OSError as e:
            raise model.ModelError(f"The workspaces could not be copied "
                                   f"before joining: {e}") from None
        self._busy = True
        self._manual = True
        self.state.forget_server()
        self.state.joined = False
        self._map_zen_containers()
        self._elsewhere = self._zen_ids() if mode == "qutebrowser" else set()
        self._set_status("syncing")
        self._call("fetch", {"since": 0},
                   lambda result: self._fetched(result, join=mode))

    def _zen_profile(self):
        """The Zen profile on this computer (the last used, or the sync's
        zen_profile option; False: none)."""
        choice = self.options.get("zen_profile")
        if choice is False or choice == "":
            return None
        try:
            return zen.find_profile(choice or None)
        except zen.ZenError:
            return None

    def _zen_ids(self):
        """The spaces, folders and tabs the Zen profile here has."""
        profile = self._zen_profile()
        if profile is None:
            return set()
        try:
            sidebar, _ = zen.read_profile(profile)
        except (zen.ZenError, OSError, ValueError):
            return set()
        ids = set()
        for tab in sidebar.get("tabs") or []:
            if isinstance(tab, dict) and not tab.get("zenIsEmpty") \
                    and not tab.get("zenIsGlance"):
                ids.add(tab.get("zenSyncId"))
        for folder in sidebar.get("folders") or []:
            if isinstance(folder, dict) and not folder.get("splitViewGroup"):
                ids.add(folder.get("id"))
        for space in sidebar.get("spaces") or []:
            if isinstance(space, dict):
                ids.add(space.get("uuid"))
        return {i for i in ids if isinstance(i, str) and i}

    def _map_zen_containers(self):
        """The containers here came from a Zen profile (:ws-import-zen) with
        the same numbers: that profile's sync ids for them, so they aren't
        doubled on the server."""
        profile = self._zen_profile()
        if profile is None:
            return
        try:
            path = os.path.join(profile["path"], "zen-spaces-sync.json")
            with open(path, encoding="utf-8") as f:
                mapping = (json.load(f) or {}).get("containers") or {}
        except (OSError, ValueError, AttributeError, KeyError):
            return
        known = set(self.state.containers.values())
        for cid, guid in mapping.items():
            try:
                number = int(cid)
            except ValueError:
                continue
            if isinstance(guid, str) and guid not in known \
                    and str(number) not in self.state.containers \
                    and self.man.store.container(number) is not None:
                self.state.containers[str(number)] = guid
                known.add(guid)

    def _fetched(self, result, join=None):
        if not result.get("ok"):
            self._finish(result)
            return
        records = result.get("records") or []
        sync_id = result.get("syncID")
        if join is None and self.state.sync_id and sync_id != self.state.sync_id:
            # Zen's Spaces sync was reset (on some device): read it all
            # again and merge, as Zen does after a reset.
            self.state.forget_server()
            self.state.sync_id = sync_id
            self._call("fetch", {"since": 0}, self._fetched)
            return
        self.state.sync_id = sync_id
        host = Host(self.man)
        normal = self.normal_tabs()
        try:
            if join is not None:
                elsewhere, self._elsewhere = self._elsewhere, set()
                applied = self.man.apply_sync(lambda: zen_sync.join(
                    self.man.store, self.state, host, records, normal, join,
                    elsewhere))
                skip = set()
            else:
                applied = self.man.apply_sync(lambda: zen_sync.apply(
                    self.man.store, self.state, host, records, normal))
                skip = applied.applied if applied else set()
        except model.ModelError as e:
            self._finish({"ok": False, "error": "join", "message": str(e)})
            return
        if applied and applied.failed:
            qb.log_error("workspaces: zen sync: records that didn't go in: "
                         + "; ".join(f"{k}: {v}" for k, v in
                                     list(applied.failed.items())[:10]))
        self.state.last_modified = float(result.get("lastModified") or 0)
        incoming = len(applied.applied) if applied else 0
        self._upload(skip, incoming, result.get("backoff"))

    def _upload(self, skip, incoming, backoff):
        self.man.capture_all()
        projected = zen_sync.project(self.man.store, self.state,
                                     self.normal_tabs())
        out = zen_sync.outgoing(self.state, projected, skip)
        if not out:
            self._finish({"ok": True, "backoff": backoff}, (incoming, 0))
            return
        records = []
        for record_id, entry in out.items():
            clear = zen_sync.cleartext(record_id, entry)
            records.append({"id": record_id, "deleted": True} if entry is None
                           else {"id": record_id, "cleartext": clear})
        self._call("upload", {"records": records,
                              "ifUnmodifiedSince": self.state.last_modified},
                   lambda result: self._uploaded(result, projected, incoming))

    def _uploaded(self, result, projected, incoming):
        if not result.get("ok"):
            if result.get("error") == "conflict":
                # Another device wrote first: what it wrote comes in next.
                self._again = True
                self._finish({"ok": True}, (incoming, 0))
            else:
                self._finish(result)
            return
        zen_sync.mark_uploaded(self.state, projected, result.get("success") or [])
        failed = result.get("failed") or {}
        if failed:
            qb.log_error("workspaces: zen sync: records the server refused: "
                         + "; ".join(f"{k}: {v}" for k, v in
                                     list(failed.items())[:10]))
        self.state.last_modified = float(result.get("lastModified")
                                         or self.state.last_modified)
        self._finish(result, (incoming, len(result.get("success") or [])))

    def _finish(self, result, counts=None):
        self._busy = False
        backoff = result.get("backoff")
        if backoff:
            self._backoff_until = time.time() + float(backoff)
        manual, self._manual = self._manual, False
        if result.get("ok"):
            self.state.last_sync = time.time()
            self.counts = counts or (0, 0)
            self._shown_error = None
            self._save_state()
            self._set_status("ok")
            if manual:
                incoming, outgoing = self.counts
                qb.info(f"Synced with Zen: {incoming} in, {outgoing} out.")
        else:
            self._save_state()
            self._fail(result, show=manual)
        if self._again:
            self._again = False
            QTimer.singleShot(1000, self.sync)

    def _fail(self, result, show=False):
        kind = result.get("error") or "internal"
        text = result.get("message") or kind
        if kind in ("signed-out", "keys-changed"):
            self.signed_in = False
        self._set_status("error", text)
        if show or self._shown_error != (kind, text):
            self._shown_error = (kind, text)
            qb.error(f"Sync with Zen: {text}")
