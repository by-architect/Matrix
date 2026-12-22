# address-hook — the part of qutebrowser's config.py that makes Ctrl+L work
# like a browser's address bar: :matrix-address-edit.
#
# Returns Python text; default.nix adds it to config.py
# (programs.qutebrowser.extraConfig). How it works:
#   1. The command line gets `:open ` and the current address, or, on a
#      search page made with one of the search shortcuts (url.searchengines,
#      default.nix), that search's words, after its shortcut ("yy lofi"; none
#      for DEFAULT), as Firefox and Zen show a search's words.
#   2. That part is selected: typing replaces it with something new, the
#      arrow keys edit it, and Enter opens it in this tab (:open, no -t).
#   3. A page counts as a search when its site and path are a shortcut's, the
#      shortcut's {} field holds the words, and its other fields match (gh's
#      type=repositories); anything else shows the address.
# qutebrowser drops what config.py imported once it has run, so its modules
# are imported when the command runs, not here. Written without the two
# sequences a Nix '' string treats specially, so nothing here is escaped.
{ ... }:

''
# Matrix address bar (modules/home-manager/apps/qutebrowser/address-hook.nix):
# :matrix-address-edit (Ctrl+L) edits the address, or the search's words.
def _matrix_address():
    from qutebrowser.api import cmdutils
    from qutebrowser.misc import objects

    name = "matrix-address-edit"
    if name in objects.commands:
        return  # :config-source runs config.py again
    slots = ("{}", "{quoted}", "{unquoted}", "{semiquoted}")

    def place(parts):
        host = parts.netloc.lower()
        if host.startswith("www."):
            host = host[4:]
        return (parts.scheme, host, parts.path.rstrip("/"))

    def search_words(url, engines):
        """'<shortcut> <words>' (only the words for DEFAULT) when url is a
        search made with one of the engines, else None."""
        from urllib.parse import parse_qsl, urlsplit
        current = urlsplit(url)
        values = dict(parse_qsl(current.query, keep_blank_values=True))
        for key, template in engines.items():
            parts = urlsplit(template)
            slot, fixed = None, {}
            for field, value in parse_qsl(parts.query, keep_blank_values=True):
                if value in slots:
                    slot = field
                else:
                    fixed[field] = value
            if slot is None or place(parts) != place(current):
                continue
            words = values.get(slot, "").strip()
            if not words or any(values.get(f) != v for f, v in fixed.items()):
                continue
            if key != "DEFAULT":
                return key + " " + words
            if words.split()[0] not in engines:  # else read as that shortcut
                return words
        return None

    @cmdutils.register(name=name)
    @cmdutils.argument("win_id", value=cmdutils.Value.win_id)
    def matrix_address_edit(win_id: int) -> None:
        """Edit the address, as a browser's address bar does (Ctrl+L).

        The command line gets :open with the current address, or on a search
        page the search's words after its shortcut, selected: typing replaces
        them, the arrow keys edit them, and Enter opens it in this tab.
        """
        from qutebrowser.config import config
        from qutebrowser.qt.core import QTimer, QUrl
        from qutebrowser.utils import objreg

        browser = objreg.get("tabbed-browser", scope="window", window=win_id)
        try:
            url = browser.current_url()
        except Exception:
            url = QUrl()
        empty = ("", "about:blank", config.val.url.default_page.toString())
        text = ""
        if url.isValid() and url.toString() not in empty:
            encoded = url.toString(QUrl.ComponentFormattingOption.FullyEncoded)
            text = (search_words(encoded, config.val.url.searchengines)
                    or url.toDisplayString())
        line = objreg.get("status-command", scope="window", window=win_id)
        start = len(":open ")
        line.cmd_set_text(":open " + text)
        if text:
            # Once the command line has the focus, so nothing undoes it.
            QTimer.singleShot(0, lambda: line.setSelection(start, len(text)))


_matrix_address()
''
