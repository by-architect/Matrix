"""matrix-hosts: qutebrowser's custom DNS entries, from the runner (Alt+Enter).

  add      asks for an entry in the picker: an address and the names it stands
           for, as in /etc/hosts ("203.0.113.7 example.com www.example.com");
           an address alone is for the site of the tab shown. A name that had
           an entry already gets the new address.
  remove   lists the entries in the picker; the one picked goes.
  list     says the entries in qutebrowser's status bar.

The entries are a hosts file of qutebrowser's own (HOSTS below, by default
~/.local/share/qutebrowser/matrix-hosts, next to the workspaces' tabs), in
/etc/hosts' form, so it can be edited by hand too: an address, then its
names; # starts a comment. A name starting with *. stands for every name
under it (*.example.com: a.example.com and x.a.example.com, not example.com).

Only the tabs that go through custom DNS use them ("Custom DNS for this tab",
"Custom DNS for qutebrowser: on" in the runner): matrix-qute-route (proxy.py)
connects to the entry's address for a name that has one, and as usual for
the rest. A change counts at once: the connections that went the old way are
closed, so the next page load goes the new way (Alt+R).

routes/default.nix builds it with writePython3Bin (flake8 at build time),
putting the picker's path and the file's in for @picker@ and @hosts@.
"""

import ipaddress
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.parse

PICKER = "@picker@"
HOSTS = "@hosts@"

LABEL = r"[a-z0-9_](?:[a-z0-9_-]{0,61}[a-z0-9_])?"
NAME = re.compile(rf"(?:\*\.)?(?:{LABEL}\.)*{LABEL}")


def qute(command):
    """A command for qutebrowser (it started this as a userscript)."""
    fifo = os.environ.get("QUTE_FIFO")
    if fifo:
        with open(fifo, "w") as f:
            f.write(command.replace("\n", " ") + "\n")
    else:
        print(command)


def say(text, error=False):
    qute(("message-error " if error else "message-info ")
         + json.dumps("Custom DNS: " + text, ensure_ascii=False))


def address_of(word):
    """The address a word is (IPv4 or IPv6, [v6] too), or None."""
    word = word.strip()
    if word.startswith("[") and word.endswith("]"):
        word = word[1:-1]
    try:
        return str(ipaddress.ip_address(word))
    except ValueError:
        return None


def name_of(word):
    """A host name as the entries keep it (lower case, punycode for other
    letters, no dot at the end), or None when it can be none."""
    word = word.strip().rstrip(".").lower()
    if "://" in word:   # a whole address pasted: its host
        word = (urllib.parse.urlsplit(word).hostname or "").rstrip(".")
    wild = word.startswith("*.")
    if wild:
        word = word[2:]
    if word and not word.isascii():
        try:
            word = word.encode("idna").decode("ascii")
        except UnicodeError:
            return None
    word = ("*." if wild else "") + word
    if len(word) > 253 or not NAME.fullmatch(word) or address_of(word.removeprefix("*.")):
        return None
    return word


def read_lines():
    try:
        with open(HOSTS, encoding="utf-8") as f:
            return f.read().splitlines()
    except FileNotFoundError:
        return []


def entries(lines):
    """[(line number, address, name)] in the file's order, as proxy.py reads
    them (a name's first entry counts)."""
    found, seen = [], set()
    for number, line in enumerate(lines):
        words = line.split("#", 1)[0].split()
        if len(words) < 2:
            continue
        address = address_of(words[0])
        if address is None:
            continue
        for word in words[1:]:
            name = word.lower().rstrip(".")
            if NAME.fullmatch(name) and name not in seen:
                seen.add(name)
                found.append((number, address, name))
    return found


def without(lines, names):
    """The lines with these names taken out (a line left with no name goes)."""
    kept = []
    for line in lines:
        body, hash_, comment = line.partition("#")
        words = body.split()
        if len(words) < 2 or address_of(words[0]) is None:
            kept.append(line)
            continue
        left = [w for w in words[1:] if w.lower().rstrip(".") not in names]
        if len(left) == len(words) - 1:
            kept.append(line)
        elif left:
            kept.append("\t".join([words[0]] + left) + (f"  #{comment}" if hash_ else ""))
    return kept


def write_lines(lines):
    """The file whole, at once (the proxy reads it when it is replaced)."""
    folder = os.path.dirname(HOSTS) or "."
    os.makedirs(folder, exist_ok=True)
    if not lines:
        lines = ["# qutebrowser's custom DNS entries (routes/hosts.py): an address, then its names."]
    handle, tmp = tempfile.mkstemp(prefix=".matrix-hosts-", dir=folder)
    with os.fdopen(handle, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, HOSTS)


def picker(args, text=None):
    """The picker's answer, or None for Esc."""
    try:
        done = subprocess.run([PICKER] + args, input=text, capture_output=True, text=True,
                              stdin=None if text is not None else subprocess.DEVNULL)
    except OSError as e:
        say(f"the picker did not start ({e})", error=True)
        return None
    answer = done.stdout.strip()
    return answer if done.returncode == 0 and answer else None


def current_host():
    host = (urllib.parse.urlsplit(os.environ.get("QUTE_URL", "")).hostname or "").lower()
    return host if name_of(host) else ""


def parse_entry(text, here=""):
    """(address, [names]) from what was typed: an address and names in any
    order, or an address alone for the tab's site (here). Raises ValueError
    with the reason."""
    words = text.replace(",", " ").split()
    addresses = [a for a in (address_of(w) for w in words) if a]
    if len(addresses) != 1:
        raise ValueError("type one address (like 203.0.113.7) and the names it is for")
    names, bad = [], []
    for word in words:
        if address_of(word):
            continue
        name = name_of(word)
        if name is None:
            bad.append(word)
        elif name not in names:
            names.append(name)
    if bad:
        raise ValueError(f"{', '.join(bad)} can't be a host name")
    if not names:
        if not here:
            raise ValueError("say which names it is for: this tab shows no site")
        names = [here]
    return addresses[0], names


def add(text=None):
    here = current_host()
    if text is None:
        hint = "203.0.113.7 example.com, more names after it"
        if here:
            hint += f"; an address alone: for {here}"
        text = picker(["--input", "--prompt", "Custom DNS › ", "--placeholder", hint])
        if text is None:
            return 0
    try:
        address, names = parse_entry(text, here)
    except ValueError as e:
        say(str(e), error=True)
        return 1
    lines = without(read_lines(), set(names))
    lines.append("\t".join([address] + names))
    write_lines(lines)
    say(f"{' '.join(names)} → {address}. Tabs that go through custom DNS use it "
        "(the runner: Custom DNS for this tab, or for qutebrowser).")
    return 0


def remove(pick=None):
    lines = read_lines()
    found = entries(lines)
    if not found:
        say(f"no entry yet ({HOSTS}): Custom DNS: add an entry, in the runner")
        return 0
    if pick is None:
        labels = "".join(f"{name}  →  {address}\n" for _, address, name in found)
        answer = picker(["--index", "--prompt", "Remove › ", "--placeholder", "Search the entries"], labels)
        if answer is None or not answer.isdigit() or int(answer) >= len(found):
            return 0
        pick = int(answer)
    _, address, name = found[pick]
    write_lines(without(lines, {name}))
    say(f"{name} → {address} is gone")
    return 0


def show():
    found = entries(read_lines())
    if not found:
        say(f"no entry yet ({HOSTS}): Custom DNS: add an entry, in the runner")
    else:
        say("; ".join(f"{name} → {address}" for _, address, name in found))
    return 0


def main(args):
    if args[:1] == ["add"]:
        return add(" ".join(args[1:]) if len(args) > 1 else None)
    if args == ["remove"]:
        return remove()
    if args == ["list"]:
        return show()
    print(__doc__.strip(), file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
