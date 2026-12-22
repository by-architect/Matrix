# The fct-watch reader: kernel audit events in, fct-style JSON records out.
#
# Returns the program text; default.nix builds it with writePython3Bin,
# which runs flake8 over it at build time. Written without the two
# sequences a Nix '' string treats specially, so nothing here is escaped.
{ ... }:

''
"""fct-watch: log file changes made by any program.

Reads the kernel's audit events, keeps the ones that create, delete, rename
or link a file under the watched folders, and writes one JSON record per
change in the shape every matrix log uses: host, date, service, command,
status, name, source, target, total, size, data, log, epoch.

  fct-watch --config config.json            live, from the kernel
  fct-watch --config config.json --stdin    test: auditd log lines on stdin,
                                            records on stdout, no /proc reads
"""

import argparse
import collections
import datetime
import errno
import json
import os
import pwd
import re
import select
import signal
import socket
import struct
import sys
import time

NETLINK_AUDIT = 9
READLOG_GROUP = 1  # the kernel's read-only audit broadcast
SO_RCVBUFFORCE = getattr(socket, "SO_RCVBUFFORCE", 33)

TYPES = {1300: "SYSCALL", 1302: "PATH", 1307: "CWD", 1320: "EOE", 1327: "PROCTITLE"}

B64 = 0xC000003E
B32 = 0x40000003
SYSCALLS = {
    B64: {2: "open", 85: "creat", 257: "openat", 437: "openat2",
          82: "rename", 264: "renameat", 316: "renameat2",
          87: "unlink", 263: "unlinkat", 84: "rmdir", 83: "mkdir", 258: "mkdirat",
          86: "link", 265: "linkat", 88: "symlink", 266: "symlinkat"},
    B32: {5: "open", 8: "creat", 295: "openat", 437: "openat2",
          38: "rename", 302: "renameat", 353: "renameat2",
          10: "unlink", 301: "unlinkat", 40: "rmdir", 39: "mkdir", 296: "mkdirat",
          9: "link", 303: "linkat", 83: "symlink", 304: "symlinkat"},
}

# Which argument holds the folder a relative name starts from ("dirfd").
DIRFD = {"openat": 0, "openat2": 0, "mkdirat": 0, "unlinkat": 0, "symlinkat": 1}
AT_FDCWD = 0xFFFFFF9C
AT_REMOVEDIR = 0x200

MAX_SPAN = 30.0      # a long burst still writes a record this often (seconds)
STORM_GROUPS = 10    # one program busy in this many folders at once -> merge them
RECENT_SECONDS = 600
SAMPLES = 20
PROCTITLE_MAX = 128  # the kernel cuts the command line at this many bytes
UNNAMED = "a folder that could not be named"

HEADER = re.compile(r"audit\((\d+)\.(\d+):(\d+)\):\s?(.*)", re.S)
LOGLINE = re.compile(r"type=(\S+)\s+msg=(audit\(.*)", re.S)
HEXSTR = re.compile(r"[0-9A-F]+")
INTERPRETER = re.compile(r"^((ba|da|z|k)?sh|python[0-9.]*|perl[0-9.]*|node|ruby[0-9.]*)$")


# --------------------------------------------------------------- parsing


def decode(value):
    """An audit string field: "quoted", hex-encoded, or (null)."""
    if value is None or value == "(null)":
        return None
    if len(value) >= 2 and value[0] == '"' and value[-1] == '"':
        return value[1:-1]
    if len(value) % 2 == 0 and HEXSTR.fullmatch(value):
        return bytes.fromhex(value).decode("utf-8", "replace")
    return value


def fields_of(text):
    # auditd's "enriched" format adds names after a 0x1d byte; not needed.
    text = text.split("\x1d", 1)[0]
    out = {}
    for token in text.split():
        key, sep, value = token.partition("=")
        if sep:
            out[key] = value
    return out


class Pending:
    """The records of one kernel event, collected until it is complete."""

    def __init__(self, ts, serial):
        self.ts = ts
        self.serial = serial
        self.syscall = None
        self.cwd = None
        self.paths = []
        self.argv = []
        self.title_len = 0


class Assembler:
    def __init__(self, on_event):
        self.pending = {}
        self.on_event = on_event

    def record(self, rtype, text):
        m = HEADER.match(text)
        if not m:
            return
        ts = int(m.group(1)) + int(m.group(2)) / 1000.0
        serial = int(m.group(3))
        body = m.group(4)
        ev = self.pending.get(serial)
        if rtype == "EOE":
            if ev is not None:
                self.finish(serial)
            return
        if rtype not in ("SYSCALL", "CWD", "PATH", "PROCTITLE"):
            return
        if ev is None:
            ev = self.pending[serial] = Pending(ts, serial)
        f = fields_of(body)
        if rtype == "SYSCALL":
            ev.syscall = f
        elif rtype == "CWD":
            ev.cwd = decode(f.get("cwd"))
        elif rtype == "PATH":
            ev.paths.append(f)
        else:
            raw = f.get("proctitle", "")
            title = decode(raw) or ""
            ev.title_len = len(raw) // 2 if HEXSTR.fullmatch(raw or "x") else len(title)
            ev.argv = [a for a in title.split("\x00") if a != ""]
            # The command line is the last record of an event.
            self.finish(serial)

    def finish(self, serial):
        ev = self.pending.pop(serial, None)
        if ev is not None and ev.syscall is not None:
            self.on_event(ev)

    def expire(self, now, force=False):
        for serial in sorted(self.pending):
            if force or now - self.pending[serial].ts > 2.0:
                self.finish(serial)


# --------------------------------------------------------------- matching


class Patterns:
    """Paths to skip. "*" matches anything, "/" included; a pattern that
    names a folder also covers everything inside it."""

    def __init__(self, patterns):
        self.prefixes = []
        parts = []
        for p in patterns:
            if any(c in p for c in "*?["):
                parts.append(glob_regex(p))
            elif p:
                self.prefixes.append(p.rstrip("/") or "/")
        self.regex = re.compile("|".join(parts)) if parts else None

    def match(self, path):
        if path is None:
            return False
        for pre in self.prefixes:
            if path == pre or path.startswith(pre + "/") or pre == "/":
                return True
        return bool(self.regex and self.regex.fullmatch(path))


def glob_regex(pattern):
    out = []
    for c in pattern:
        if c == "*":
            out.append(".*")
        elif c == "?":
            out.append(".")
        else:
            out.append(re.escape(c))
    return "(?:%s)(?:/.*)?" % "".join(out)


def clean_name(name):
    """.foo-wrapped (a Nix wrapper) is foo."""
    name = os.path.basename(name or "")
    if name.startswith(".") and name.endswith("-wrapped"):
        name = name[1:-len("-wrapped")]
    return name


def command_name(comm, exe, argv):
    prog = clean_name(exe) or clean_name(comm)
    if INTERPRETER.match(prog or "") and len(argv) > 1:
        for arg in argv[1:]:
            if arg == "-c":
                return prog
            if arg.startswith("-"):
                continue
            return clean_name(arg) or prog
    return prog or "?"


def mode_kind(item, default):
    try:
        kind = int(item.get("mode", ""), 8) & 0o170000
    except ValueError:
        return default
    return {0o040000: "folder", 0o120000: "link", 0o100000: "file"}.get(kind, default)


def norm(path):
    return os.path.normpath(path) if path else path


def size_mb(nbytes):
    return "%d.%d" % (nbytes // 1048576, (nbytes % 1048576) * 10 // 1048576)


def plural(n, word):
    return "%d %s" % (n, word if n == 1 else word + "s")


# --------------------------------------------------------------- changes


class Proc:
    __slots__ = ("pid", "ppid", "uid", "auid", "comm", "exe", "argv", "command", "unit", "user", "login")


class Change:
    __slots__ = ("ts", "proc", "action", "kind", "path", "src", "replaced", "name", "atomic")

    def __init__(self, ts, proc, action, kind, path, src=None, replaced=False, name=None):
        self.ts, self.proc, self.action, self.kind = ts, proc, action, kind
        self.path, self.src, self.replaced = path, src, replaced
        self.name = os.path.basename(name or path or "?")
        self.atomic = False


class Group:
    """Changes by one program in one folder, close together in time."""

    def __init__(self, change, tree=False):
        self.proc = change.proc
        self.action = change.action
        self.first = self.last = change.ts
        self.dst_dir = None
        self.src_dir = None
        self.unnamed = 0
        self.tree = tree
        self.count = 0
        self.kinds = collections.Counter()
        self.samples = []
        self.replaced = 0
        self.pending = True
        self.merged_into = None

    def home(self):
        g = self
        while g.merged_into is not None:
            g = g.merged_into
        return g

    def add(self, change):
        self.count += 1
        self.kinds[change.kind] += 1
        self.last = max(self.last, change.ts)
        self.replaced += 1 if change.replaced else 0
        if change.path:
            self.dst_dir = common(self.dst_dir, os.path.dirname(change.path))
        else:
            self.unnamed += 1
        if change.src:
            self.src_dir = common(self.src_dir, os.path.dirname(change.src))
        if len(self.samples) < SAMPLES:
            self.samples.append(change)

    def remove(self, path):
        """Take back a change that turned out to be a temp file."""
        for c in self.samples:
            if c.path == path:
                self.samples.remove(c)
                self.kinds[c.kind] -= 1
                break
        else:
            kind = self.kinds.most_common(1)[0][0] if self.kinds else "file"
            self.kinds[kind] -= 1
        self.count -= 1

    def merge(self, other):
        self.count += other.count
        self.kinds.update(other.kinds)
        self.first = min(self.first, other.first)
        self.last = max(self.last, other.last)
        self.replaced += other.replaced
        self.unnamed += other.unnamed
        self.dst_dir = common(self.dst_dir, other.dst_dir)
        self.src_dir = common(self.src_dir, other.src_dir)
        self.samples = (self.samples + other.samples)[:SAMPLES]
        other.merged_into = self
        other.pending = False


class Watcher:
    def __init__(self, config, emit, live):
        self.cfg = config
        self.emit = emit
        self.live = live
        self.key = config.get("key", "fct-watch")
        self.host = config["host"]
        self.roots = [r.rstrip("/") or "/" for r in config["paths"]]
        self.ignore = Patterns(config.get("ignore", []))
        self.ignore_commands = set(config.get("ignoreCommands", []))
        self.burst = float(config.get("burstSeconds", 1))
        self.groups = {}
        self.trees = {}
        self.storming = {}
        self.live_groups = collections.Counter()
        self.recent = collections.OrderedDict()
        self.inode_dirs = collections.OrderedDict()
        self.fd_dirs = {}
        self.units = {}
        self.users = {}

    # ----- who did it

    def proc_of(self, ev):
        sc = ev.syscall
        p = Proc()
        p.pid = int(sc.get("pid", "0"))
        p.ppid = int(sc.get("ppid", "0"))
        p.uid = int(sc.get("uid", "-1"))
        p.auid = int(sc.get("auid", "4294967295"))
        p.comm = decode(sc.get("comm")) or "?"
        p.exe = decode(sc.get("exe")) or ""
        p.argv = ev.argv
        if self.live and ev.title_len >= PROCTITLE_MAX:
            p.argv = self.full_cmdline(p.pid, ev.argv) or ev.argv
        p.command = command_name(p.comm, p.exe, p.argv)
        p.user = self.user_name(p.uid)
        p.login = self.user_name(p.auid) if p.auid not in (p.uid, 4294967295) else None
        p.unit = self.unit_of(p.pid, p.ppid) if self.live else None
        return p

    def full_cmdline(self, pid, argv):
        try:
            with open("/proc/%d/cmdline" % pid, "rb") as f:
                full = [a for a in f.read().decode("utf-8", "replace").split("\x00") if a != ""]
        except OSError:
            return None
        # Only if it is still the same program: a pid can be reused.
        return full if full[:1] == argv[:1] else None

    def user_name(self, uid):
        if uid < 0 or uid == 4294967295:
            return None
        if uid not in self.users:
            try:
                self.users[uid] = pwd.getpwuid(uid).pw_name
            except KeyError:
                self.users[uid] = str(uid)
        return self.users[uid]

    def unit_of(self, pid, ppid):
        now = time.time()
        hit = self.units.get(pid)
        if hit and now - hit[0] < 30:
            return hit[1]
        unit = None
        # A short-lived process may be gone already; its parent shares
        # its cgroup, and so its unit.
        for p in (pid, ppid):
            try:
                with open("/proc/%d/cgroup" % p) as f:
                    unit = unit_from_cgroup(f.read())
                break
            except OSError:
                continue
        if len(self.units) > 4096:
            self.units.clear()
        self.units[pid] = (now, unit)
        return unit

    # ----- where it happened

    def remember_dir(self, item, path):
        if not path or not item or not item.get("inode"):
            return
        key = (item.get("dev"), item.get("inode"))
        self.inode_dirs[key] = path
        self.inode_dirs.move_to_end(key)
        if len(self.inode_dirs) > 20000:
            self.inode_dirs.popitem(last=False)

    def dir_of_fd(self, pid, fd, parent):
        """The folder a directory handle points at. Checked against the
        folder's inode, because by the time the event is read the process
        may have closed that handle and opened another folder under it."""
        key = (parent.get("dev"), parent.get("inode")) if parent else None
        hit = self.fd_dirs.get((pid, fd))
        if hit and hit[0] == key:
            return hit[1]
        if key in self.inode_dirs:
            return self.inode_dirs[key]
        if not self.live:
            return None
        try:
            path = os.readlink("/proc/%d/fd/%d" % (pid, fd))
            st = os.stat(path)
        except OSError:
            return None
        if parent is not None and str(st.st_ino) != parent.get("inode"):
            return None
        if len(self.fd_dirs) > 4096:
            self.fd_dirs.clear()
        self.fd_dirs[(pid, fd)] = (key, path)
        return path

    def resolve(self, ev, item, args, fd_arg, parent):
        name = decode(item.get("name")) if item else None
        if not name:
            return None
        if name.startswith("/"):
            path = norm(name)
        else:
            fd = AT_FDCWD if fd_arg is None else args[fd_arg] & 0xFFFFFFFF
            base = ev.cwd if fd == AT_FDCWD else self.dir_of_fd(int(ev.syscall.get("pid", "0")), fd, parent)
            if not base:
                return None
            path = norm(os.path.join(base, name))
        self.remember_dir(parent, os.path.dirname(path))
        return path

    # ----- one kernel event -> changes

    def keys_of(self, sc):
        return (decode(sc.get("key")) or "").split("\x01")

    def interpret(self, ev):
        sc = ev.syscall
        if self.key not in self.keys_of(sc) or sc.get("success") != "yes":
            return []
        try:
            arch = int(sc.get("arch", "0"), 16)
            call = SYSCALLS.get(arch, {}).get(int(sc.get("syscall", "-1")))
            args = [int(sc.get("a%d" % i, "0"), 16) for i in range(4)]
        except ValueError:
            return []
        if call is None:
            return []
        parents = [p for p in ev.paths if p.get("nametype") == "PARENT"]
        creates = [p for p in ev.paths if p.get("nametype") == "CREATE"]
        deletes = [p for p in ev.paths if p.get("nametype") == "DELETE"]
        first_parent = parents[0] if parents else None
        proc = self.proc_of(ev)

        def made(kind, fd_arg):
            if not creates:
                return []
            item = creates[-1]
            path = self.resolve(ev, item, args, fd_arg, first_parent)
            if kind == "folder":
                self.remember_dir(item, path)
            return [Change(ev.ts, proc, "create", kind, path, name=decode(item.get("name")))]

        if call in ("open", "openat", "openat2", "creat"):
            return made("file", DIRFD.get(call))
        if call in ("mkdir", "mkdirat"):
            return made("folder", DIRFD.get(call))
        if call in ("symlink", "symlinkat"):
            return made("link", DIRFD.get(call))
        if call in ("link", "linkat"):
            return made("hard link", 2 if call == "linkat" else None)
        if call in ("unlink", "unlinkat", "rmdir"):
            if not deletes:
                return []
            item = deletes[0]
            folder = call == "rmdir" or (call == "unlinkat" and args[2] & AT_REMOVEDIR)
            kind = "folder" if folder else mode_kind(item, "file")
            path = self.resolve(ev, item, args, DIRFD.get(call), first_parent)
            return [Change(ev.ts, proc, "delete", kind, path, name=decode(item.get("name")))]
        # rename, renameat, renameat2
        if not deletes:
            return []
        old = deletes[0]
        new = creates[-1] if creates else (deletes[1] if len(deletes) > 1 else None)
        if new is None:
            return []
        # The name being written over shows up as a second DELETE.
        replaced = any(d is not old and d.get("name") == new.get("name") for d in deletes[1:])
        is_at = call != "rename"
        src = self.resolve(ev, old, args, 0 if is_at else None, first_parent)
        dst = self.resolve(ev, new, args, 2 if is_at else None, parents[1] if len(parents) > 1 else first_parent)
        kind = mode_kind(old, "file")
        if kind == "folder" and dst:
            self.remember_dir(old, dst)
        return [Change(ev.ts, proc, "rename", kind, dst, src, replaced, name=decode(new.get("name")))]

    # ----- filters and temp files

    def watched(self, path):
        return bool(path) and any(path == r or path.startswith(r + "/") or r == "/" for r in self.roots)

    def command_ignored(self, proc):
        names = {proc.command, proc.comm, clean_name(proc.comm), clean_name(proc.exe), os.path.basename(proc.exe)}
        return bool(names & self.ignore_commands)

    def handle_event(self, ev):
        for change in self.interpret(ev):
            self.handle_change(change)

    def handle_change(self, c):
        if self.command_ignored(c.proc):
            return
        if not (self.watched(c.path) or self.watched(c.src)):
            # Unresolved names still count when the program works inside
            # a watched folder; the kernel only reported it for that reason.
            if c.path or c.src:
                return
        pid = c.proc.pid
        self.expire_recent(c.ts)

        if c.action == "delete" and c.path:
            rec = self.recent.pop((pid, c.path), None)
            if rec is not None:
                group = rec[1].home() if rec[1] else None
                if group is None or group.pending:
                    # Made and removed again by the same program: a temp
                    # file, nothing to log.
                    if group is not None:
                        group.remove(c.path)
                    return

        if c.action == "rename" and c.src:
            rec = self.recent.pop((pid, c.src), None)
            if rec is not None:
                group = rec[1].home() if rec[1] else None
                if group is None or group.pending:
                    # Written under a temp name, then renamed into place:
                    # the usual "safe save". One record for the real name.
                    if group is not None:
                        group.remove(c.src)
                    c.action = "update" if c.replaced else "create"
                    c.src = None
                    c.atomic = True

        if c.action == "rename":
            skip = self.ignore.match(c.path) and (c.src is None or self.ignore.match(c.src))
        else:
            skip = self.ignore.match(c.path)

        group = None if skip else self.add(c)
        if c.action == "create" and c.path:
            self.recent[(pid, c.path)] = (c.ts, group)
            if len(self.recent) > 50000:
                self.recent.popitem(last=False)

    def expire_recent(self, now):
        while self.recent:
            key, (ts, _) = next(iter(self.recent.items()))
            if now - ts <= RECENT_SECONDS:
                break
            self.recent.popitem(last=False)

    # ----- bursts

    def add(self, c):
        a = os.path.dirname(c.path) if c.path else None
        b = os.path.dirname(c.src) if c.src else None
        pid = c.proc.pid
        storm_key = (pid, c.action)
        since = self.storming.get(storm_key)
        if since is not None and c.ts - since <= self.burst:
            tree = self.trees.get(storm_key)
            if tree is None or not tree.pending:
                tree = self.trees[storm_key] = Group(c, tree=True)
            tree.add(c)
            self.storming[storm_key] = c.ts
            return tree
        key = (pid, c.action, a, b)
        g = self.groups.get(key)
        if g is not None and g.pending:
            g.add(c)
            return g
        if self.live_groups[storm_key] >= STORM_GROUPS:
            # Busy in many folders at once (rm -r, a git clone, an npm
            # install): from here on, one record per program, not per folder.
            tree = self.trees[storm_key] = Group(c, tree=True)
            for k in [k for k, g in self.groups.items() if k[:2] == storm_key]:
                tree.merge(self.groups.pop(k))
            self.live_groups[storm_key] = 0
            tree.add(c)
            self.storming[storm_key] = c.ts
            return tree
        g = self.groups[key] = Group(c)
        self.live_groups[storm_key] += 1
        g.add(c)
        return g

    def flush(self, now, force=False):
        done = []
        for key, g in list(self.groups.items()):
            if force or now - g.last > self.burst or now - g.first > MAX_SPAN:
                del self.groups[key]
                self.live_groups[key[:2]] -= 1
                g.pending = False
                done.append(g)
        for key, g in list(self.trees.items()):
            if force or now - g.last > self.burst or now - g.first > MAX_SPAN:
                del self.trees[key]
                g.pending = False
                done.append(g)
                if force or now - g.last > self.burst:
                    self.storming.pop(key, None)
        for g in sorted(done, key=lambda g: g.first):
            if g.count > 0:
                self.emit(self.render(g))

    # ----- records

    def render(self, g):
        p = g.proc
        verb = {"create": "created", "delete": "deleted", "rename": "moved", "update": "updated"}[g.action]
        if g.count == 1 and g.samples:
            c = g.samples[0]
            what = c.kind
            if c.action == "rename" and c.src and c.path and os.path.dirname(c.src) == os.path.dirname(c.path):
                verb = "renamed"
            text = "%s %s" % (verb, what)
            if c.action == "rename" and c.replaced:
                text += ", replacing the one that was there"
            if c.action == "update":
                text = "updated %s (saved over the old one)" % what
            name = c.name
            source = c.src if c.action == "rename" else (c.path if c.action == "delete" else None)
            target = c.path if c.action != "delete" else None
            if c.path is None:
                text += " in " + UNNAMED
            size = self.size_of(c)
        else:
            src_dir, dst_dir = g.src_dir, g.dst_dir
            where = "under" if g.tree else "in"
            counts = ", ".join(plural(n, k) for k, n in sorted(g.kinds.items()) if n > 0)
            if g.action == "rename" and src_dir and src_dir == dst_dir:
                text = "renamed %s %s %s" % (counts, where, dst_dir)
            elif g.action == "rename":
                text = "moved %s from %s to %s" % (counts, src_dir or UNNAMED, dst_dir or UNNAMED)
            else:
                text = "%s %s %s %s" % (verb, counts, where, dst_dir or UNNAMED)
            if g.unnamed and dst_dir:
                text += " (%d in folders that could not be named)" % g.unnamed
            source = src_dir if g.action == "rename" else (dst_dir if g.action == "delete" else None)
            target = None if g.action == "delete" else dst_dir
            name = os.path.basename(dst_dir or "") or "?"
            size = None
            if g.last - g.first >= 1:
                text += " over %d seconds" % int(g.last - g.first)
        data = self.data_of(g)
        cmdline = " ".join(p.argv) if p.argv else p.comm
        if len(cmdline) > 500:
            cmdline = cmdline[:500] + "..."
        return {
            "host": self.host,
            "date": iso(g.first),
            "service": "fct-watch",
            "command": p.command,
            "status": "success",
            "name": name,
            "source": source,
            "target": target,
            "total": str(g.count),
            "size": size,
            "data": data,
            "log": "%s. Command: %s" % (text, cmdline),
            "epoch": str(int(g.first)),
        }

    def data_of(self, g):
        p = g.proc
        action = {"create": "created", "delete": "deleted", "rename": "moved", "update": "updated"}[g.action]
        parts = ["action=" + action, "pid=%d" % p.pid, "ppid=%d" % p.ppid]
        if p.user:
            parts.append("user=" + p.user)
        parts.append("uid=%d" % p.uid)
        if p.login:
            parts.append("login=" + p.login)
        if p.unit:
            parts.append("unit=" + p.unit)
        if p.exe:
            parts.append("exe=" + p.exe)
        if g.replaced:
            parts.append("replaced=%d" % g.replaced)
        return " ".join(quote(x) for x in parts)

    def size_of(self, c):
        # Only a file renamed into place is known to be complete.
        if not self.live or not (c.atomic or c.action == "rename") or not c.path:
            return None
        try:
            st = os.stat(c.path)
        except OSError:
            return None
        return size_mb(st.st_size) if os.path.isfile(c.path) else None


def common(a, b):
    """The deepest folder containing both."""
    if not a or not b:
        return a or b
    try:
        return os.path.commonpath([a, b])
    except ValueError:
        return a


def quote(part):
    key, _, value = part.partition("=")
    return '%s="%s"' % (key, value) if " " in value else part


def unit_from_cgroup(text):
    for line in text.splitlines():
        if not line.startswith("0::"):
            continue
        comps = line[3:].strip("/").split("/")
        user = any(c.startswith("user@") for c in comps)
        for comp in reversed(comps):
            if comp.endswith(".service") or comp.endswith(".scope"):
                if comp.startswith("docker-") and len(comp) > 30:
                    comp = comp[:19] + ".scope"
                if user and not comp.startswith("user@"):
                    comp += " (user)"
                return comp
    return None


def iso(ts):
    return datetime.datetime.fromtimestamp(ts).astimezone().isoformat(timespec="seconds")


# --------------------------------------------------------------- output


class Output:
    """The log file: one JSON record per line, a cap per minute, and a
    size limit after which the file is renamed to <log>.1."""

    def __init__(self, cfg, stdout=False):
        self.path = cfg["logPath"]
        self.host = cfg["host"]
        self.max_bytes = int(cfg.get("maxBytes", 16 * 1024 * 1024))
        self.per_minute = int(cfg.get("maxRecordsPerMinute", 300))
        self.stdout = stdout
        self.fd = None
        self.written = collections.deque()
        self.skipped = 0
        self.skipped_since = None
        self.clock = time.time

    def open(self):
        os.makedirs(os.path.dirname(self.path), exist_ok=True)
        self.fd = os.open(self.path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o644)

    def write_line(self, record):
        line = (json.dumps(record, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8", "replace")
        if self.stdout:
            sys.stdout.write(line.decode("utf-8"))
            sys.stdout.flush()
            return
        if self.fd is None:
            self.open()
        try:
            st = os.fstat(self.fd)
            gone = os.stat(self.path).st_ino != st.st_ino
        except OSError:
            gone = True
        if gone:
            os.close(self.fd)
            self.open()
        elif st.st_size + len(line) > self.max_bytes:
            os.close(self.fd)
            os.replace(self.path, self.path + ".1")
            self.open()
        os.write(self.fd, line)

    def record(self, record):
        now = self.clock()
        while self.written and now - self.written[0] > 60:
            self.written.popleft()
        self.report_skipped(now)
        if len(self.written) >= self.per_minute:
            if self.skipped == 0:
                self.skipped_since = now
            self.skipped += 1
            return
        self.written.append(now)
        self.write_line(record)

    def report_skipped(self, now, force=False):
        if self.skipped and (force or now - self.skipped_since >= 60):
            self.write_line(self.note("warn", "rate limit", "Skipped %d file-change records in the last minute: more than %d a minute. Raise maxRecordsPerMinute, or add the busy folder to extraIgnore." % (self.skipped, self.per_minute), now))
            self.skipped = 0

    def note(self, status, name, text, ts=None):
        ts = self.clock() if ts is None else ts
        return {"host": self.host, "date": iso(ts), "service": "fct-watch", "command": "fct-watch",
                "status": status, "name": name, "source": None, "target": None, "total": None,
                "size": None, "data": None, "log": text, "epoch": str(int(ts))}


# --------------------------------------------------------------- running


def open_audit_socket():
    s = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_AUDIT)
    try:
        # A big buffer rides out bursts; forcing it needs CAP_NET_ADMIN.
        s.setsockopt(socket.SOL_SOCKET, SO_RCVBUFFORCE, 64 * 1024 * 1024)
    except OSError:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8 * 1024 * 1024)
    s.bind((0, 1 << (READLOG_GROUP - 1)))
    return s


def drop_privileges(user):
    if os.getuid() != 0:
        return
    pw = pwd.getpwnam(user)
    os.setgroups([])
    os.setgid(pw.pw_gid)
    os.setuid(pw.pw_uid)
    os.environ["HOME"] = pw.pw_dir


def netlink_records(data):
    off = 0
    while off + 16 <= len(data):
        length, mtype = struct.unpack_from("=IH", data, off)
        end = off + length if 16 <= length <= len(data) - off else len(data)
        yield mtype, data[off + 16:end].rstrip(b"\x00").decode("utf-8", "replace")
        off = (end + 3) & ~3


def run_stdin(cfg):
    out = Output(cfg, stdout=True)
    clock = [0.0]
    out.clock = lambda: clock[0]
    watcher = Watcher(cfg, out.record, live=False)
    asm = Assembler(watcher.handle_event)
    for line in sys.stdin:
        m = LOGLINE.match(line.strip())
        if not m:
            continue
        rtype = m.group(1)
        h = HEADER.match(m.group(2))
        if h:
            clock[0] = max(clock[0], int(h.group(1)) + int(h.group(2)) / 1000.0)
        asm.record(rtype, m.group(2))
        asm.expire(clock[0])
        watcher.flush(clock[0])
    asm.expire(clock[0], force=True)
    watcher.flush(clock[0], force=True)
    out.report_skipped(clock[0], force=True)


def run_live(cfg):
    sock = open_audit_socket()
    drop_privileges(cfg["user"])
    out = Output(cfg)
    watcher = Watcher(cfg, out.record, live=True)
    asm = Assembler(watcher.handle_event)
    stop = []
    signal.signal(signal.SIGTERM, lambda *_: stop.append(1))
    signal.signal(signal.SIGINT, lambda *_: stop.append(1))
    out.write_line(out.note("started", "fct-watch", "Watching %s for file changes by any program." % ", ".join(cfg["paths"])))
    sock.setblocking(False)
    lost = 0
    lost_reported = 0.0
    try:
        while not stop:
            try:
                ready, _, _ = select.select([sock], [], [], 0.25)
            except InterruptedError:
                ready = []
            for _ in range(10000 if ready else 0):
                try:
                    data = sock.recv(65536)
                except BlockingIOError:
                    break
                except OSError as e:
                    if e.errno == errno.ENOBUFS:
                        lost += 1
                        continue
                    raise
                for mtype, text in netlink_records(data):
                    rtype = TYPES.get(mtype)
                    if rtype:
                        asm.record(rtype, text)
            now = time.time()
            asm.expire(now)
            watcher.flush(now)
            out.report_skipped(now)
            if lost and now - lost_reported >= 60:
                out.write_line(out.note("warn", "missed events", "Some file changes were not seen: the kernel sent them faster than they could be read."))
                lost, lost_reported = 0, now
    finally:
        now = time.time()
        asm.expire(now, force=True)
        watcher.flush(now, force=True)
        out.report_skipped(now, force=True)
        out.write_line(out.note("success", "fct-watch", "Stopped watching."))


def main():
    ap = argparse.ArgumentParser(description="Log file changes made by any program.")
    ap.add_argument("--config", required=True)
    ap.add_argument("--stdin", action="store_true",
                    help="read auditd log lines from stdin and print records (for tests)")
    args = ap.parse_args()
    with open(args.config) as f:
        cfg = json.load(f)
    if args.stdin:
        run_stdin(cfg)
    else:
        run_live(cfg)


if __name__ == "__main__":
    main()
''
