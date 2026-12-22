# download-script — matrix-download: a download qutebrowser hands over
# (downloads-hook.nix), saved where the path picker says, done by fct
# (aria2c) like the downloads of Zen's fct add-on.
#
# Returns the program text; default.nix builds it with writePython3Bin, which
# runs flake8 over it at build time. Written without the two sequences a Nix
# '' string treats specially, so nothing here is escaped.
#
# picker: matrix-path-picker in the user's profile ("" without the path
# picker). host: fct-browser-host in the user's profile. notify: notify-send.
{ picker, host, notify }:

''
"""matrix-download: qutebrowser's downloads, done by fct (aria2c).

  matrix-download <request>   a download qutebrowser's downloads hook handed
                              over (the request file, in this user's folder
                              in memory, is read and deleted): where to save
                              it is asked in the path picker (save mode),
                              unless qutebrowser asks nothing
                              (downloads.location.prompt), and it goes to
                              fct-browser-host as Zen's fct add-on sends it,
                              which starts fct-download (aria2c, `fct status`,
                              the bar, a notification when it is done)
  matrix-download on | off    qutebrowser downloads by itself (off) or not
                              (on); kept in ~/.local/state/matrix-download

A download fct could not take is marked, so starting it again within 10
minutes lets qutebrowser download it itself.
"""

import hashlib
import json
import os
import struct
import subprocess
import sys
import tempfile

PICKER = "${picker}"
HOST = "${host}"
NOTIFY = "${notify}"
STATE = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "matrix-download")


def runtime(*parts):
    path = os.path.join(os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}", "matrix-download", *parts)
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    return path


def qute(command):
    """A command for qutebrowser, when started by it as a userscript."""
    if "QUTE_FIFO" in os.environ:
        with open(os.environ["QUTE_FIFO"], "w") as fifo:
            fifo.write(command + "\n")


def notify(title, text, urgency="normal"):
    subprocess.run([NOTIFY, "-u", urgency, "-a", "qutebrowser", title, text], check=False)


def safe_name(name):
    name = os.path.basename((name or "").replace("\x00", "")).strip()
    return name if name not in ("", ".", "..") else "download"


def free_path(directory, name):
    """directory/name, or name (1), name (2), … when that is taken."""
    stem, dot, ext = name.partition(".") if not name.startswith(".") else (name, "", "")
    path, n = os.path.join(directory, name), 1
    while os.path.lexists(path) or os.path.lexists(path + ".fct-part"):
        path = os.path.join(directory, f"{stem} ({n}){dot}{ext}")
        n += 1
    return path


def ask_where(suggested):
    """The file to save to, from the path picker in save mode; None when it was cancelled."""
    with tempfile.NamedTemporaryFile("r", prefix="matrix-download-", dir=runtime(), delete=False) as out:
        path = out.name
    try:
        done = subprocess.run([PICKER, "0", "0", "1", suggested, path], check=False)
        with open(path) as f:
            chosen = f.readline().strip()
    finally:
        os.remove(path)
    return chosen if done.returncode == 0 and chosen else None


def hand_over(request):
    """The request fct-browser-host takes from Zen's add-on (native messaging: its length,
    four bytes, then the JSON), and its answer."""
    data = json.dumps(request).encode()
    try:
        done = subprocess.run([HOST], input=struct.pack("=I", len(data)) + data, capture_output=True,
                              timeout=60, check=False)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"ok": False, "error": f"fct-browser-host did not run ({e})"}
    answer = done.stdout
    if len(answer) < 4:
        return {"ok": False, "error": done.stderr.decode(errors="replace").strip() or "fct-browser-host gave no answer"}
    try:
        return json.loads(answer[4:4 + struct.unpack("=I", answer[:4])[0]])
    except ValueError:
        return {"ok": False, "error": "fct-browser-host's answer is not JSON"}


def mark(url):
    """Handed over (or tried): started again within 10 minutes, qutebrowser downloads it itself."""
    with open(runtime("handed", hashlib.sha256(url.encode()).hexdigest()), "w"):
        pass


def download(path):
    with open(path) as f:
        request = json.load(f)
    os.remove(path)
    url, name = request["url"], safe_name(request.get("name"))
    directory = request.get("directory") or os.path.expanduser("~/Downloads")
    if request.get("prompt") and PICKER:
        out = ask_where(os.path.join(directory, name))
        if out is None:
            return 0   # cancelled: no download
    else:
        os.makedirs(directory, exist_ok=True)
        out = free_path(directory, name)
    out = os.path.abspath(os.path.expanduser(out))
    answer = hand_over({"url": url, "out": out, "referrer": request.get("referrer") or "",
                        "userAgent": request.get("userAgent") or "", "cookies": request.get("cookies") or "",
                        "from": "qutebrowser"})
    mark(url)
    if not answer.get("ok"):
        notify("Download not handed to aria2c", f"{os.path.basename(out)}: {answer.get('error')}\n"
               "Start it again within 10 minutes: qutebrowser downloads it itself.", "critical")
        return 1
    return 0


def switch(on):
    flag = os.path.join(STATE, "off")
    os.makedirs(STATE, exist_ok=True)
    if on and os.path.exists(flag):
        os.remove(flag)
    elif not on:
        with open(flag, "w"):
            pass
    qute("message-info " + json.dumps("Downloads go to aria2c (fct status shows them)" if on
                                      else "qutebrowser downloads by itself", ensure_ascii=False))
    return 0


def main(args):
    if args in (["on"], ["off"]):
        return switch(args[0] == "on")
    if len(args) == 1 and args[0].endswith(".json") and os.path.isfile(args[0]):
        return download(args[0])
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
''
