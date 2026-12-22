"""Desktop side of the interactive OpenShell terminal. No clipboard socket is shared."""

import errno
import os
from pathlib import Path
import pty
import re
import select
import signal
import subprocess as sp
import sys
import tempfile
import termios
import tty
from urllib.parse import unquote, urlsplit
import uuid


def enabled(action):
    return (action in ("codex", "open") and sys.stdin.isatty() and sys.stdout.isatty()
            and bool(os.environ.get("WAYLAND_DISPLAY")))


def clipboard(*args):
    return sp.check_output(["wl-paste", "--no-newline", *args], timeout=8,
                           stdin=sp.DEVNULL, stderr=sp.DEVNULL)


def file_list(raw):
    files = []
    for line in raw.decode().splitlines():
        if not line or line.startswith("#") or line in ("copy", "cut"):
            continue
        uri = urlsplit(line)
        path = Path(unquote(uri.path))
        if (uri.scheme != "file" or uri.netloc not in ("", "localhost") or not path.is_absolute()
                or not str(path).isprintable() or path.is_symlink() or not path.is_file()):
            raise ValueError("Paste regular local files only")
        files.append(path)
    if not files:
        raise ValueError("No files to paste")
    return files


def upload(host, name, path):
    leaf = re.sub(r"[^A-Za-z0-9_.+-]", "_", path.name)[:180]
    dest = f"/tmp/pm-{uuid.uuid4().hex}-{leaf}"
    sp.run(["openshell", "-g", host, "--workspace", "default", "sandbox", "upload",
            "--no-git-ignore", name, str(path), dest], timeout=120, stdin=sp.DEVNULL,
           stdout=sp.DEVNULL, stderr=sp.DEVNULL, check=True)
    return dest


def bracketed(text):
    # Never let clipboard content end a bracketed paste or inject terminal commands.
    clean = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]", "", text)
    return b"\033[200~" + clean.encode() + b"\033[201~"


def paste(host, sandbox, confirm):
    types = clipboard("--list-types").decode().splitlines()
    for mime in ("text/uri-list", "x-special/gnome-copied-files"):
        if mime in types:
            files = file_list(clipboard("--type", mime))
            # A web page can also put a file URI on the clipboard.
            name = sandbox()
            if not confirm(files, name):
                return b""
            return b" ".join(bracketed(upload(host, name, path)) for path in files)
    for mime in ("image/png", "image/jpeg", "image/webp"):
        if mime in types:
            with tempfile.TemporaryDirectory() as folder:
                image = Path(folder) / ("clipboard." + mime.partition("/")[2])
                image.write_bytes(clipboard("--type", mime))
                return bracketed(upload(host, sandbox(), image))
    return bracketed(clipboard("--type", "text").decode())


def confirm_files(paths, name):
    print(f"\r\nSend to {name}?\r\n" + "\r\n".join(map(str, paths)) + "\r\n[y/N] ",
          end="", file=sys.stderr, flush=True)
    return os.read(0, 1).lower() == b"y"


class TerminalCopy:
    """Forward Codex's OSC 52 text writes through the host tmux passthrough."""

    def __init__(self):
        self.pending = b""

    def feed(self, data):
        data = self.pending + data
        self.pending = b""
        # PTY reads may split a clipboard sequence anywhere, even at ESC.
        start = data.rfind(b"\033]52;")
        if start >= 0 and b"\a" not in data[start:] and b"\033\\" not in data[start:]:
            if len(data) - start <= 2**20:
                self.pending = data[start:]
                data = data[:start]
        elif data.endswith((b"\033", b"\033]", b"\033]5", b"\033]52")):
            start = data.rfind(b"\033")
            self.pending = data[start:]
            data = data[:start]
        return re.sub(rb"\x1b\]52;c?;[A-Za-z0-9+/]+=*(?:\x07|\x1b\\)",
                      lambda m: b"\033Ptmux;" + m[0].replace(b"\033", b"\033\033") + b"\033\\", data)


def write_all(fd, data):
    while data:
        data = data[os.write(fd, data):]


def terminal(command, host, sandbox, action):
    # Keep the interactive command on a real TTY, including its terminal size.
    pid, master = pty.fork()
    if not pid:
        try:
            os.execvp(command[0], command)
        finally:
            os._exit(127)

    def resize(*_):
        termios.tcsetwinsize(master, termios.tcgetwinsize(0))

    old = signal.signal(signal.SIGWINCH, resize)
    attrs = termios.tcgetattr(0)
    copy = TerminalCopy() if os.environ.get("TMUX") else None
    shortcut = {b"\033v", b"\033[118;3u"}
    if action == "codex":
        shortcut.update((b"\x16", b"\033[118;5u", b"\033[27;5;118~"))
    in_paste = False
    tail = b""
    try:
        resize()
        tty.setraw(0)
        while True:
            ready, _, _ = select.select([0, master], [], [])
            if master in ready:
                try:
                    out = os.read(master, 65536)
                except OSError as error:
                    if error.errno == errno.EIO:
                        break
                    raise
                if not out:
                    break
                write_all(1, copy.feed(out) if copy else out)
            if 0 in ready:
                data = os.read(0, 65536)
                if not data:
                    break
                if not in_paste and data in shortcut:
                    try:
                        data = paste(host, sandbox, confirm_files)
                    except (ValueError, OSError, sp.SubprocessError) as exc:
                        print(f"\r\npm shell paste failed ({type(exc).__name__}). "
                              "Check the clipboard and selected shell.\r", file=sys.stderr)
                        data = b""
                    resize()
                    os.kill(pid, signal.SIGWINCH)
                else:
                    for marker in re.findall(rb"\x1b\[(20[01])~", tail + data):
                        in_paste = marker == b"200"
                    tail = (tail + data)[-5:]
                write_all(master, data)
    finally:
        signal.signal(signal.SIGWINCH, old)
        termios.tcsetattr(0, termios.TCSADRAIN, attrs)
        os.close(master)
    raise SystemExit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
