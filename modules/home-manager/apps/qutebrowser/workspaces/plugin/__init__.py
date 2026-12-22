"""Zen-like workspaces for qutebrowser.

Spaces, each with its own pinned tabs (in folders and subfolders) and normal
tabs; Essentials shown in every space; containers (own cookies and logins)
per space or per tab; a sidebar showing it all; :ws-* commands for the keys;
and everything saved in Zen's layout (so Zen's own spaces can be brought over
with :ws-import-zen). See manager.py for how it works.

config.py loads it (the Nix module writes this):

    import workspaces
    workspaces.setup(c, config, position="left", width=250)

Options:
    position      "left" or "right": where the sidebar is.
    width         its width in pixels at first (dragging it is remembered).
    show          whether it is shown at first (:ws-sidebar toggles it).
    hide_tab_bar  hide qutebrowser's tab bar (the sidebar lists the tabs).
    pins_navigate a pinned tab goes to other pages, as in Zen (off:
                  qutebrowser's way, :open in a pinned tab opens a new tab).
    routes        VPN, Tor and custom DNS per tab and for all of qutebrowser
                  (route.py): {"port": the proxy's port (content.proxy),
                  "ovpn_folder": where the .ovpn files are, "hosts_file":
                  the custom DNS entries}; None: off.
    sync          sync with Zen (sync.py): {"helper": the matrix-zen-sync
                  program (a path, or a list: program and arguments),
                  "normal_tabs": normal tabs too (Zen's "normal tabs"
                  setting; default True), "interval": seconds between
                  syncs (300)}; None: off. The servers' addresses
                  (auth_url, content_url, token_url, profile_url) are for
                  the tests.
"""

DEFAULTS = {"position": "left", "width": 250, "show": True,
            "hide_tab_bar": True, "pins_navigate": True, "routes": None,
            "sync": None}


def setup(c, config, **options):
    """Start the workspaces (or, on :config-source, take new options)."""
    del config
    # Everything is imported now: qutebrowser drops the modules config.py
    # imported once it has run, so nothing may be imported later.
    from . import (commands, icons, manager, model, qb,  # noqa: F401
                   route, sidebar, storage, sync, theme, zen, zen_folder,
                   zen_sync)

    unknown = set(options) - set(DEFAULTS)
    if unknown:
        raise ValueError("workspaces.setup: unknown options "
                         + ", ".join(sorted(unknown)))
    opts = dict(DEFAULTS, **options)
    if opts["position"] not in ("left", "right"):
        raise ValueError('workspaces.setup: position is "left" or "right"')
    if opts["sync"] is not None:
        if not isinstance(opts["sync"], dict) or not opts["sync"].get("helper"):
            raise ValueError('workspaces.setup: sync is {"helper": ...} or None')
        unknown = set(opts["sync"]) - set(sync.DEFAULTS)
        if unknown:
            raise ValueError("workspaces.setup: unknown sync options "
                             + ", ".join(sorted(unknown)))
    if opts["hide_tab_bar"]:
        c.tabs.show = "never"
    if opts["pins_navigate"]:
        # The spaces' pinned tabs are qutebrowser-pinned too (so :tab-only
        # keeps them); qutebrowser would open every :open of them in a new tab.
        c.tabs.pinned.frozen = False

    st = qb.state()
    if st.hooks is None:
        st.hooks = manager.App(opts)
        qb.install()
        if qb.windows():
            # Set up in a running qutebrowser (:config-source): take the
            # window there is now instead of waiting for a new one.
            from qutebrowser.qt.core import QTimer
            QTimer.singleShot(0, st.hooks.attach_existing)
    else:
        st.hooks.apply_options(opts)
    if not st.commands:
        commands.register()
        st.commands = True
