"""matrix_adblock: element hiding, YouTube ad removal and list fixes for
qutebrowser.

qutebrowser's own blocker (Brave's adblock engine, adblock.nix) only stops
requests. The lists it downloads also say which parts of pages are ads
(EasyList's "##" element hiding rules), and the engine answers that for any
page; qutebrowser just never asks. This plugin does, the way Brave does and
qutebrowser's open pull request #7629 would, without changing qutebrowser:

1. As a page is about to load (a main-frame navigation), the engine's rules
   for it (url_cosmetic_resources: the site's own) become a style the new
   page gets as it is created, so those ads never show. Page scripts the
   lists bring (scriptlets) go in too, when the engine has them.
2. The lists' general rules (##.ad-unit, on every site) are found by the
   page's class and id names (hidden_class_id_selectors). A watch script in
   the page sends each name the first time it shows up: as the page loads,
   and whenever it adds or changes elements later (ads put in after the load,
   more of the page as it scrolls). The rules come back as a style within
   milliseconds. A list can turn this off for a site (generichide), as
   EasyList does for YouTube.
3. On YouTube, youtube.js takes the ads out of YouTube's answers before the
   player reads them, and runs an ad that still starts to its end.
4. The lists are fixed as qutebrowser reads them (_fix_list), for its engine
   (the adblock package 0.6.0, from 2022): it knows no "!#if" lines, and it
   takes one kind of rule for every site. Which lists were read is written
   down for the update timer (matrix-adblock-lists.json in the data folder).

It follows the blocker: nothing for a page where content.blocking.enabled is
off (the runner's "Adblock off" switches), nothing without Brave's engine,
and only http and https pages.

config.py loads it (adblock.nix writes this):

    import matrix_adblock
    matrix_adblock.setup(c, config, hide_elements=True, youtube=True, lists="<hash>")

qutebrowser loads its QtWebEngine parts and the blocker only after config.py
has run, so this patches only browsertab, which is there already, and the
rest when the first tab is made. qutebrowser also forgets the modules
config.py imported, so :config-source imports this one again: its state
lives on qutebrowser's objects module, where the new import finds it, so the
patches stay one set and new options reach them.
"""

import functools
import io
import json
import os
import re
import secrets
import sys
import time
import weakref

_DIR = os.path.dirname(os.path.abspath(__file__))


def _shared():
    """The plugin's state, where an import of it after :config-source finds it."""
    fresh = {
        "installed": False,
        "options": {"hide_elements": True, "youtube": True, "lists": ""},
        "youtube_js": "",
        "logged": set(),
        # Starts the watch script's console messages (_marker).
        "secret": secrets.token_hex(12),
    }
    try:
        from qutebrowser.misc import objects
    except ImportError:  # outside qutebrowser, to try _fix_list
        return fresh
    shared = getattr(objects, "matrix_adblock", None)
    if not isinstance(shared, dict):
        shared = objects.matrix_adblock = fresh
    # Kept from an older version of this file (a rebuild, then :config-source).
    for key, value in fresh.items():
        shared.setdefault(key, value)
    for key, value in fresh["options"].items():
        shared["options"].setdefault(key, value)
    return shared


_STATE = _shared()
_OPTIONS = _STATE["options"]

# Names of this plugin's scripts in a page's QtWebEngine script collection.
_STYLE_SCRIPT = "matrix_adblock_style"
_PAGE_SCRIPT = "matrix_adblock_page"
_WATCH_SCRIPT = "matrix_adblock_watch"
_YOUTUBE_SCRIPT = "matrix_adblock_youtube"

# QtWebEngine's world for the page's own scripts (QWebEngineScript.MainWorld).
_MAIN_WORLD = 0

# Without the watch script (when the console could not be patched), the
# general rules are looked up at load, then again after these many
# milliseconds, for what the page adds later.
_GENERIC_PASSES_MS = (0, 1500, 5000, 15000)

# Which lists were read last, next to qutebrowser's adblock-cache.dat.
_LISTS_READ = "matrix-adblock-lists.json"

_YOUTUBE_HOSTS = ("youtube.com", "youtube-nocookie.com")

# YouTube's ad parts, next to EasyList's rules for it.
_YOUTUBE_SELECTORS = (
    "#masthead-ad", "#player-ads", "ytd-ad-slot-renderer",
    "ytd-in-feed-ad-layout-renderer", "ytd-promoted-sparkles-web-renderer",
    "ytd-promoted-video-renderer", "ytd-banner-promo-renderer",
    "ytd-statement-banner-renderer",
    "ytd-rich-item-renderer:has(ytd-ad-slot-renderer)",
    "ytd-rich-section-renderer:has(ytd-statement-banner-renderer)",
    ".ytd-player-legacy-desktop-watch-ads-renderer", ".ytp-ad-overlay-container",
    ".ytp-ad-message-container", "ytd-merch-shelf-renderer",
)

# Run as the new page is created (in qutebrowser's own world, as its user
# stylesheet is): adds a <style> to the page's root as soon as there is one,
# and puts it back if the page drops it. It does not insist on being the last
# child: qutebrowser's own stylesheet does, and two that do move each other
# forever and hang the page.
_STYLE_JS = """
(() => {
  const css = %s;
  const style = document.createElement("style");
  style.setAttribute("data-matrix-adblock", "page");
  style.textContent = css;
  let root = null;
  const keep = () => {
    if (!document.documentElement) return;
    if (root !== document.documentElement) {
      root = document.documentElement;
      watcher.observe(root, { childList: true });
    }
    if (!style.isConnected) root.appendChild(style);
  };
  const watcher = new MutationObserver(keep);
  watcher.observe(document, { childList: true });
  keep();
})();
"""

# Run as the new page is created, in qutebrowser's own world (the page's
# scripts cannot see it): each class and id name, the first time the page
# shows it, goes to Python as a console message that starts with a secret
# marker. qutebrowser hands every console message to the page's
# javaScriptConsoleMessage (_patch_console), and the answer is a style with
# the general rules the names match (_on_watched). Names are read with
# getAttribute: a form's .id can be one of its fields.
_WATCH_JS = """
(() => {
  const marker = %s;
  const seen = window.__matrixAdblockSeen ||
    (window.__matrixAdblockSeen = { classes: new Set(), ids: new Set() });
  let classes = [], ids = [];
  const take = (el) => {
    const id = el.getAttribute("id");
    if (id && !seen.ids.has(id)) { seen.ids.add(id); ids.push(id); }
    const names = el.getAttribute("class");
    if (!names) return;
    for (const name of names.split(/\\s+/)) {
      if (name && !seen.classes.has(name)) { seen.classes.add(name); classes.push(name); }
    }
  };
  const scan = (node) => {
    if (node.nodeType !== 1) return;
    take(node);
    if (node.firstElementChild) {
      for (const el of node.querySelectorAll("[class], [id]")) take(el);
    }
  };
  const send = () => {
    while (classes.length || ids.length) {
      console.debug(marker + JSON.stringify({
        host: location.hostname, classes: classes.splice(0, 1000), ids: ids.splice(0, 1000),
      }));
    }
  };
  new MutationObserver((records) => {
    for (const record of records) {
      if (record.type === "attributes") take(record.target);
      else for (const node of record.addedNodes) scan(node);
    }
    send();
  }).observe(document, {
    childList: true, subtree: true, attributes: true, attributeFilter: ["class", "id"],
  });
  if (document.documentElement) scan(document.documentElement);
  send();
})();
"""

# The page's class and id names not sent before (without the watch script).
_COLLECT_JS = """
(() => {
  const seen = window.__matrixAdblockSeen ||
    (window.__matrixAdblockSeen = { classes: new Set(), ids: new Set() });
  const classes = [], ids = [];
  for (const el of document.querySelectorAll("[class], [id]")) {
    if (el.id && !seen.ids.has(el.id)) { seen.ids.add(el.id); ids.push(el.id); }
    for (const name of el.classList) {
      if (!seen.classes.has(name)) { seen.classes.add(name); classes.push(name); }
    }
  }
  return { classes: classes, ids: ids };
})()
"""

# One more <style>, for the general rules found for the page.
_ADD_STYLE_JS = """
(() => {
  const style = document.createElement("style");
  style.setAttribute("data-matrix-adblock", "generic");
  style.textContent = %s;
  (document.head || document.documentElement).appendChild(style);
})();
"""

# What is true for qutebrowser in the lists' "!#if" lines (uBlock Origin's
# names): a Chromium browser on a desktop, reading uBlock Origin's syntax
# without its HTML filtering. Every other name is false, as uBlock Origin
# takes names it does not know: env_firefox, env_safari, env_mobile, ext_ubol
# (uBlock Origin Lite), cap_html_filtering, adguard, ...
_LIST_ENV = frozenset({"env_chromium", "ext_ublock", "cap_user_stylesheet"})
_IF_TOKEN = re.compile(r"\|\||&&|!|\(|\)|[A-Za-z0-9_]+")
_GENERICHIDE = frozenset({"generichide", "ghide"})


def setup(c, config, **options):
    """Start the plugin (or, on :config-source, take new options)."""
    del c, config
    unknown = set(options) - set(_OPTIONS)
    if unknown:
        raise ValueError("matrix_adblock.setup: unknown options "
                         + ", ".join(sorted(unknown)))
    _OPTIONS.update(options)
    with open(os.path.join(_DIR, "youtube.js"), encoding="utf-8") as f:
        _STATE["youtube_js"] = f.read()
    if _STATE["installed"]:
        return

    # Imported now: qutebrowser forgets what config.py imported once it ran.
    # All are loaded before config.py, so these are qutebrowser's own.
    from qutebrowser.browser import browsertab
    from qutebrowser.config import config as qbconfig
    from qutebrowser.qt.core import QTimer, QUrl
    from qutebrowser.utils import log
    _STATE.update(qbconfig=qbconfig, QTimer=QTimer, QUrl=QUrl, log=log)

    original = browsertab.AbstractTab._set_widget

    @functools.wraps(original)
    def _set_widget(self, widget):
        original(self, widget)
        try:
            _attach(self, widget)
        except Exception:
            _log_once("attach", "could not watch a tab")

    browsertab.AbstractTab._set_widget = _set_widget
    _STATE["installed"] = True


def _log_once(key, text):
    """Log an error with its traceback, once per kind, never raising."""
    if key in _STATE["logged"]:
        return
    _STATE["logged"].add(key)
    log = _STATE.get("log")
    if log is not None:
        log.misc.exception(f"matrix_adblock: {text}")


def _attach(tab, widget):
    """Watch a QtWebEngine tab's navigations and finished loads."""
    page = widget.page() if hasattr(widget, "page") else None
    if page is None or not hasattr(page, "navigation_request") or not hasattr(tab, "_scripts"):
        return  # not QtWebEngine
    ref = weakref.ref(tab)
    # For the console messages of the page's watch script (_on_watched).
    page._matrix_adblock_tab = ref
    _STATE["console"] = _patch_console(page)
    _patch_blocker()
    page.navigation_request.connect(functools.partial(_on_navigation, ref))
    tab.load_finished.connect(functools.partial(_on_load_finished, ref))


def _engine():
    """Brave's engine, when qutebrowser blocks with it, else None."""
    blocker = _blocker()
    if blocker is None or not getattr(blocker, "enabled", False):
        return None
    return getattr(blocker, "_engine", None)


def _blocker():
    """qutebrowser's BraveAdBlocker, once its module is loaded."""
    module = sys.modules.get("qutebrowser.components.braveadblock")
    return getattr(module, "ad_blocker", None)


def _blocking_on(url):
    return bool(_STATE["qbconfig"].instance.get("content.blocking.enabled", url=url))


def _is_youtube(host):
    host = host.lower()
    return any(host == h or host.endswith("." + h) for h in _YOUTUBE_HOSTS)


def _css(selectors, styles=None):
    """One rule per selector: one the browser does not know only drops its own."""
    rules = [f"{selector} {{ display: none !important; }}" for selector in sorted(selectors or ())]
    for selector, declarations in sorted((styles or {}).items()):
        rules.append(f"{selector} {{ {'; '.join(declarations)} }}")
    return "\n".join(rules)


def _marker():
    """How the watch script's console messages start."""
    return "matrix-adblock " + _STATE["secret"] + " "


def _on_navigation(ref, navigation):
    try:
        _navigate(ref, navigation)
    except Exception:
        _log_once("navigation", "could not prepare a page")


def _navigate(ref, navigation):
    """Before a main-frame load: give the new page its rules and scripts."""
    tab = ref()
    if tab is None or not navigation.is_main_frame or not getattr(navigation, "accepted", True):
        return
    scripts = tab._scripts
    for name in (_STYLE_SCRIPT, _PAGE_SCRIPT, _WATCH_SCRIPT, _YOUTUBE_SCRIPT):
        scripts._remove_js(name)
    state = {"nav": getattr(tab, "_matrix_adblock", {}).get("nav", 0) + 1, "generic": False}
    tab._matrix_adblock = state

    url = navigation.url
    if not url.isValid() or url.scheme() not in ("http", "https"):
        return
    engine = _engine()
    if engine is None or not _blocking_on(url):
        return

    youtube = _OPTIONS["youtube"] and _is_youtube(url.host())
    css = ""
    if _OPTIONS["hide_elements"]:
        resources = engine.url_cosmetic_resources(url.toString())
        css = _css(resources.hide_selectors, resources.style_selectors)
        if resources.injected_script.strip():
            scripts._inject_js(_PAGE_SCRIPT, resources.injected_script,
                               world=_MAIN_WORLD, subframes=True)
        # The host as the page's location.hostname says it (punycode).
        host = url.host(_STATE["QUrl"].ComponentFormattingOption.FullyEncoded)
        state.update(generic=not getattr(resources, "generichide", False),
                     exceptions=set(resources.exceptions), host=host)
        if state["generic"] and _STATE.get("console"):
            scripts._inject_js(_WATCH_SCRIPT, _WATCH_JS % json.dumps(_marker()))
            state["watching"] = True
    if youtube:
        css += "\n" + _css(_YOUTUBE_SELECTORS)
        scripts._inject_js(_YOUTUBE_SCRIPT, _STATE["youtube_js"], world=_MAIN_WORLD)
    if css.strip():
        scripts._inject_js(_STYLE_SCRIPT, _STYLE_JS % json.dumps(css))


def _patch_console(page):
    """Have the page's console messages from the watch script come here (once)."""
    cls = type(page)
    if cls.__dict__.get("_matrix_adblock_console"):
        return True
    original = getattr(cls, "javaScriptConsoleMessage", None)
    if original is None:
        return False

    @functools.wraps(original)
    def javaScriptConsoleMessage(self, level, msg, line, source):
        marker = _marker()
        if isinstance(msg, str) and msg.startswith(marker):
            _on_watched(self, msg[len(marker):])
            return
        original(self, level, msg, line, source)

    cls.javaScriptConsoleMessage = javaScriptConsoleMessage
    cls._matrix_adblock_console = True
    return True


def _on_watched(page, payload):
    """Names the watch script sent: hide what the general rules say of them."""
    try:
        ref = getattr(page, "_matrix_adblock_tab", None)
        tab = ref() if ref is not None else None
        state = getattr(tab, "_matrix_adblock", None) if tab is not None else None
        if not state or not state.get("watching"):
            return
        names = json.loads(payload)
        # From the page the tab shows now: a page being left may still send.
        if not isinstance(names, dict) or str(names.get("host", "")).strip("[]") != state.get("host"):
            return
        _hide_general(tab, state, names)
    except Exception:
        _log_once("watched", "could not hide a page's general matches")


def _hide_general(tab, state, names):
    """Add a style with the general rules that match these class and id names."""
    engine = _engine()
    if engine is None:
        return
    classes = [str(n) for n in names.get("classes") or []]
    ids = [str(n) for n in names.get("ids") or []]
    if not classes and not ids:
        return
    selectors = engine.hidden_class_id_selectors(classes, ids, state.get("exceptions", set()))
    if selectors:
        tab.run_js_async(_ADD_STYLE_JS % json.dumps(_css(selectors)))


def _on_load_finished(ref, ok):
    """After a load, without the watch script: look up the general rules a few times."""
    tab = ref()
    state = getattr(tab, "_matrix_adblock", None) if tab is not None else None
    if not ok or not state or not state.get("generic") or state.get("watching"):
        return
    for delay in _GENERIC_PASSES_MS:
        _STATE["QTimer"].singleShot(delay, functools.partial(_generic_pass, ref, state["nav"]))


def _current(ref, nav):
    """The tab, while it still shows the page of navigation `nav`."""
    tab = ref()
    state = getattr(tab, "_matrix_adblock", None) if tab is not None else None
    if not state or state.get("nav") != nav or not state.get("generic"):
        return None, None
    return tab, state


def _generic_pass(ref, nav):
    try:
        tab, _state = _current(ref, nav)
        if tab is not None:
            tab.run_js_async(_COLLECT_JS, functools.partial(_on_names, ref, nav))
    except Exception:
        _log_once("collect", "could not read a page's class and id names")


def _on_names(ref, nav, names):
    try:
        tab, state = _current(ref, nav)
        if tab is not None and isinstance(names, dict):
            _hide_general(tab, state, names)
    except Exception:
        _log_once("generic", "could not hide a page's general matches")


def _patch_blocker():
    """Have qutebrowser's blocker fix each list it reads and write down which
    lists it read (once). At start, have the lists downloaded if the
    configured ones were not read. (A list that fails to download never
    finishes, so qutebrowser never reads the others either: it keeps the
    lists it has.)"""
    module = sys.modules.get("qutebrowser.components.braveadblock")
    cls = getattr(module, "BraveAdBlocker", None)
    if cls is None or cls.__dict__.get("_matrix_adblock_patched"):
        return
    read_list = cls._on_download_finished
    install = cls._on_lists_downloaded

    @functools.wraps(read_list)
    def _on_download_finished(self, fileobj, *args, **kwargs):
        try:
            fileobj.seek(0)
            fixed = _fix_list(fileobj.read().decode("utf-8"))
            fileobj = io.BytesIO(fixed.encode("utf-8"))
        except UnicodeDecodeError:
            pass  # qutebrowser's own reading says it is not utf-8
        except Exception:
            _log_once("fix", "could not fix a filter list, so it is read as it is")
        return read_list(self, fileobj, *args, **kwargs)

    @functools.wraps(install)
    def _on_lists_downloaded(self, *args, **kwargs):
        result = install(self, *args, **kwargs)
        try:
            _lists_file(self).write_text(json.dumps(
                {"lists": _OPTIONS.get("lists", ""), "read": int(time.time())}) + "\n")
        except Exception:
            _log_once("note", f"could not write {_LISTS_READ}")
        return result

    cls._on_download_finished = _on_download_finished
    cls._on_lists_downloaded = _on_lists_downloaded
    cls._matrix_adblock_patched = True
    _STATE["QTimer"].singleShot(15000, _update_if_changed)


def _lists_file(blocker):
    return blocker._cache_path.parent / _LISTS_READ


def _update_if_changed():
    """At start: download the lists when the configured ones are not the
    ones read last (the update timer asks at most once an hour)."""
    try:
        blocker = _blocker()
        wanted = _OPTIONS.get("lists")
        if blocker is None or not wanted:
            return
        try:
            read = json.loads(_lists_file(blocker).read_text()).get("lists")
        except (OSError, ValueError, AttributeError):
            read = None
        if read == wanted:
            return
        _STATE["log"].misc.info("matrix_adblock: the adblock lists changed, downloading them")
        blocker.adblock_update()
    except Exception:
        _log_once("update", "could not have the adblock lists downloaded")


def _fix_list(text):
    """A filter list as this qutebrowser's engine needs it.

    The engine (the adblock package 0.6.0, from 2022) takes every line of an
    "!#if" block as if it were true, so uBlock Origin's lists would bring
    their rules for Safari, phones and uBlock Origin Lite. Those blocks are
    kept or left out here as _LIST_ENV says, nested ones and "!#else" too.

    It also takes a generichide exception given by domain= for every site as
    soon as the rule leaves out one domain, and for none when it does not, so
    uBlock Origin's lists would turn the general hiding off everywhere: such
    rules become one rule by address per domain (_fixed_generichide).
    """
    out = []
    stack = []  # for each open !#if: (lines around it kept, its condition)
    left_out = rewritten = 0
    for line in text.splitlines():
        rule = line.strip()
        if rule.startswith("!#"):
            if rule.startswith("!#if"):
                stack.append((not stack or (stack[-1][0] and stack[-1][1]), _if_true(rule[4:])))
                continue
            if rule.startswith("!#else"):
                if stack:
                    stack[-1] = (stack[-1][0], not stack[-1][1])
                continue
            if rule.startswith("!#endif"):
                if stack:
                    stack.pop()
                continue
        if stack and not (stack[-1][0] and stack[-1][1]):
            left_out += 1
            continue
        if rule.startswith("@@") and "hide" in rule:
            fixed = _fixed_generichide(rule)
            if fixed is not None:
                out.extend(fixed)
                rewritten += 1
                continue
        out.append(line)
    log = _STATE.get("log")
    if log is not None and (left_out or rewritten):
        log.misc.debug(f"matrix_adblock: a list read with {left_out} lines for other browsers "
                       f"left out and {rewritten} generichide rules rewritten")
    return "\n".join(out) + "\n"


def _if_true(expression):
    """An "!#if" condition: names joined by !, &&, || and ( ). One that cannot
    be read is false, so its lines are left out."""
    tokens = _IF_TOKEN.findall(expression)
    if "".join(tokens) != "".join(expression.split()):
        return False
    pos = 0

    def single():
        nonlocal pos
        if pos >= len(tokens):
            raise ValueError
        token = tokens[pos]
        pos += 1
        if token == "!":
            return not single()
        if token == "(":
            value = either()
            if pos >= len(tokens) or tokens[pos] != ")":
                raise ValueError
            pos += 1
            return value
        if token in ("&&", "||", ")"):
            raise ValueError
        return token in _LIST_ENV

    def both():
        nonlocal pos
        value = single()
        while pos < len(tokens) and tokens[pos] == "&&":
            pos += 1
            value = single() and value
        return value

    def either():
        nonlocal pos
        value = both()
        while pos < len(tokens) and tokens[pos] == "||":
            pos += 1
            value = both() or value
        return value

    try:
        value = either()
    except ValueError:
        return False
    return value if pos == len(tokens) else False


def _fixed_generichide(rule):
    """@@*$ghide,domain=a.com|b.org|~www.a.com as @@||a.com^$generichide and
    @@||b.org^$generichide, which the engine takes for those sites only (and
    their subdomains: the left out ones lose their exception). Domains like
    gmx.* and /regex/ have no such form and go; other options of the rule
    (xhr) stay in a rule of their own, as a generichide rule with them never
    applies. None for a rule of another kind."""
    pattern, dollar, options = rule[2:].partition("$")
    if not dollar or pattern not in ("", "*"):
        return None
    parts = options.split(",")
    names = [part.split("=", 1)[0].strip().lower() for part in parts]
    if not _GENERICHIDE.intersection(names):
        return None
    domains, rest = None, []
    for part, name in zip(parts, names):
        if name in ("domain", "from"):
            domains = part.split("=", 1)[1].split("|") if "=" in part else []
        elif name not in _GENERICHIDE:
            rest.append(part)
    if domains is None:
        return None
    fixed = [f"@@||{domain}^$generichide" for domain in domains
             if domain and domain[0] not in "~/" and not domain.endswith(".*")]
    if rest:
        fixed.append("@@*$" + ",".join(rest + ["domain=" + "|".join(domains)]))
    return fixed
