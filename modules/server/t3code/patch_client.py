"""Attach the picker to T3's existing connection command in the pinned web build."""
import hashlib
import json
from pathlib import Path
import re
import sys


def patch(source, picker):
    # Identify useAtomCommand(connectPairing, ...) by HostedPairingRouteSurface's
    # call with a host and code. Its visible text is translated and can move.
    # Then use the instance in DesktopWebLinkCoordinator (mounted on authenticated
    # web pages). Never read or modify T3's local credential or registry storage.
    pair = re.search(r'let (?P<run>[\w$]+)=(?P<hook>[\w$]+\([\w$]+,)[\w$]+\),\[[\w$]+\]='
                     r'(?:(?!\bfunction\b).){1,3000}?await (?P=run)\(\{host:[\w$]+\.host,pairingCode:',
                     source, re.S)
    if not pair:
        raise ValueError("T3 hosted pairing command changed")
    hook = re.compile(re.escape(pair["hook"]) + r'[\w$]+\)(?=,[^{}]{1,500}window\.desktopBridge\?\.webLinks)')
    result, count = hook.subn(lambda m: "matrixProjectPicker(" + m[0] + ")", source)
    if count != 1:
        raise ValueError(f"Expected one T3 web coordinator, found {count}")
    return result + "\n" + picker + "\n"


if __name__ == "__main__":
    main, = Path(sys.argv[1]).glob("main-*.js")
    script = patch(main.read_text(), Path(sys.argv[2]).read_text())
    # T3 caches the upstream chunks for a year. Redirect every import of main
    # (including lazy pages) to the same versioned module on the shared page.
    name = "project-shells-" + hashlib.sha256(script.encode()).hexdigest()[:16] + ".js"
    main.with_name(name).write_text(script)
    mapping = json.dumps({"imports": {"/assets/" + main.name: "/assets/" + name}})
    index = main.parent.parent / "index.html"
    html = index.read_text()
    if "<head>" not in html:
        raise ValueError("T3 web page changed")
    index.write_text(html.replace("<head>", f'<head><script type="importmap">{mapping}</script>', 1))
