"""Reading and writing the workspaces file, with backups the way Zen keeps them.

The file is plain JSON in qutebrowser's data folder (Zen packs its own with
lz4; plain JSON is easier to look into, and to sync later). A save:
  1. keeps the file that was there as workspaces-backup/clean.json,
  2. writes the new one beside it and renames it over the old one, so a
     crash in the middle never leaves half a file,
  3. at most every 10 minutes, copies it to
     workspaces-backup/workspaces-<date>-<hour>.json (one per 3 hours,
     the last 20 kept), as ZenSessionManager keeps zen-sessions-backup/.
Loading falls back to clean.json and then the newest backup when the file is
missing, broken or empty.

Saving happens in a background thread (so a slow disk never freezes the
window), one save at a time, a newer save replacing one still waiting;
wait() blocks until the last one is on disk (when qutebrowser quits).
"""

import datetime
import json
import os
import shutil
import tempfile
import threading
import time

FILE_NAME = "workspaces.json"
BACKUP_DIR = "workspaces-backup"
MAX_BACKUPS = 20
BACKUP_HOUR_SPAN = 3
BACKUP_EVERY_SECONDS = 10 * 60


class StoreFile:

    """The workspaces file and its backups, in one folder."""

    def __init__(self, folder):
        self.folder = folder
        self.path = os.path.join(folder, FILE_NAME)
        self.backups = os.path.join(folder, BACKUP_DIR)
        self._last_backup = 0.0
        self._lock = threading.Lock()
        self._pending = None          # (text, on_error) waiting to be written
        self._running = False
        self._idle = threading.Event()
        self._idle.set()

    def has_data(self):
        """Whether there is a saved file (or a backup) with spaces in it."""
        return self.load()[0] is not None

    def load(self):
        """(data, path it came from), or (None, None) when there is nothing."""
        for path in [self.path] + self._backup_order():
            data = self._read(path)
            if data is not None:
                return data, path
        return None, None

    @staticmethod
    def _read(path):
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f)
        except (OSError, ValueError):
            return None
        if isinstance(data, dict) and isinstance(data.get("spaces"), list) \
                and data["spaces"]:
            return data
        return None

    def _backup_order(self):
        order = [os.path.join(self.backups, "clean.json")]
        try:
            dated = sorted((n for n in os.listdir(self.backups)
                            if n.startswith("workspaces-")), reverse=True)
        except OSError:
            dated = []
        return order + [os.path.join(self.backups, n) for n in dated]

    @staticmethod
    def _text(data):
        return json.dumps(data, ensure_ascii=False, separators=(",", ":"))

    def save(self, data):
        """Write the data now (raises OSError when the disk says no)."""
        self.wait()
        self._write(self._text(data))

    def save_in_background(self, data, on_error=None):
        """Write the data in the background; on_error(OSError) if that fails."""
        text = self._text(data)
        with self._lock:
            self._pending = (text, on_error)
            if not self._running:
                self._running = True
                self._idle.clear()
                threading.Thread(target=self._work, name="workspaces-save",
                                 daemon=True).start()

    def wait(self, timeout=30):
        """Block until every save asked for is written."""
        self._idle.wait(timeout)

    def keep_copy(self, name):
        """Copy the file as it is now into the backups, as name (kept until
        removed by hand); returns its path, or None when there is no file."""
        self.wait()
        if self._read(self.path) is None:
            return None
        os.makedirs(self.backups, exist_ok=True)
        target = os.path.join(self.backups, name)
        shutil.copyfile(self.path, target)
        return target

    def _work(self):
        while True:
            with self._lock:
                job, self._pending = self._pending, None
                if job is None:
                    self._running = False
                    self._idle.set()
                    return
            text, on_error = job
            try:
                self._write(text)
            except OSError as e:
                if on_error is not None:
                    on_error(e)

    def _write(self, text):
        os.makedirs(self.backups, exist_ok=True)
        if self._read(self.path) is not None:
            shutil.copyfile(self.path, os.path.join(self.backups, "clean.json"))
        fd, tmp = tempfile.mkstemp(dir=self.folder, prefix=".workspaces-",
                                   suffix=".tmp")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(text)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, self.path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
        if time.monotonic() - self._last_backup >= BACKUP_EVERY_SECONDS \
                or not self._last_backup:
            self._dated_backup()

    def _dated_backup(self):
        now = datetime.datetime.now()
        hour = now.hour // BACKUP_HOUR_SPAN * BACKUP_HOUR_SPAN
        name = f"workspaces-{now:%Y-%m-%d}-{hour:02d}.json"
        shutil.copyfile(self.path, os.path.join(self.backups, name))
        self._last_backup = time.monotonic()
        dated = sorted(n for n in os.listdir(self.backups)
                       if n.startswith("workspaces-"))
        for old in dated[:-MAX_BACKUPS]:
            try:
                os.remove(os.path.join(self.backups, old))
            except OSError:
                pass
