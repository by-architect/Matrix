"""The :ws-* commands (bound to keys in keyBindings, ../../default.nix).

They are registered once per qutebrowser process (register()), since a
:config-source runs config.py, and so this package, again.

Spaces     :ws-switch NAME, :ws-next, :ws-prev, :ws-focus N, :ws-new NAME,
           :ws-rename NAME, :ws-icon ICON, :ws-container NAME, :ws-move +|-,
           :ws-color COLORS (Zen's preset number, #rrggbb, none; up to
           three: a gradient; --opacity, --harmony), :ws-delete, :ws-clear
Moving     :ws-tab-next, :ws-tab-prev (the shown tabs that are awake, not
           the Essentials), :ws-tab-recent (the tabs used last, most recent
           first, while Ctrl is held), :ws-essential N, :ws-cursor-next,
           :ws-cursor-prev, :ws-cursor-open (a marked row in the sidebar:
           moved without opening, then opened like a click)
Tabs       :ws-tab-select TEXT, :ws-tab-move +|- (a row up or down the
           sidebar, into and out of the pinned tabs and their folders),
           :ws-tab-pin, :ws-tab-essential,
           :ws-tab-folder PATH, :ws-tab-space NAME|+|-, :ws-tab-container NAME,
           :ws-tab-rename NAME, :ws-tab-reset, :ws-tab-replace-pin,
           :ws-tab-unload
Folders    :ws-folder-new NAME, :ws-folder-rename NAME, :ws-folder-icon ICON,
           :ws-folder-toggle, :ws-folder-collapse-all, :ws-folder-unpack,
           :ws-folder-delete   (each on --folder PATH, or the tab's folder)
Containers (a container's name or number, or temp: a new temporary
           container, in memory only and gone with its last tab; none is a
           temporary one too, as no tab runs without a container)
           :ws-open CONTAINER [TEXT] (a new tab in a container; Alt+E asks
           the current tab's in the picker), :ws-container-new NAME,
           :ws-container-rename NAME, :ws-container-delete NAME
VPN, Tor,  (route.py; a way is tor, vpn:NAME for NAME.ovpn in the VPN
DNS        folder, dns for the custom DNS entries of the hosts file, or
           off: direct)
           :ws-tab-route WAY (the selected tab, and the tabs it opens;
           the runner's "VPN for this tab" picks the VPN), :ws-route WAY
           (all of qutebrowser; --only vpn|tor|dns: off only when that is
           on; no WAY: where everything goes now)
Zen sync   (sync.py) :ws-sync-login (Mozilla's sign-in page, in a private
           window; it then offers to send these spaces), :ws-sync-join
           [qutebrowser|merge|zen] (once), :ws-sync (now; it also runs by
           itself), :ws-sync-logout
Other      :ws-sidebar [show|hide|toggle], :ws-save, :ws-import-zen [PROFILE]
"""

import contextlib

from . import model, qb, route, theme, zen
from .model import ModelError


@contextlib.contextmanager
def _errors():
    try:
        yield
    except (ModelError, zen.ZenError) as e:
        raise qb.CommandError(str(e)) from None


def _step_tab(man, step):
    """Select the tab step rows away among the shown ones that are awake,
    round at the ends: the space's pinned tabs (not those in closed folders)
    and normal tabs, not the sleeping ones (they would load; the sidebar's
    marked row, Ctrl+Alt+j/k, reaches them) and not the Essentials. From an
    Essential: the first or the last."""
    store = man.store
    current = man.current_id()
    essentials = set(store.essentials)
    rows = [tab_id for tab_id in store.visible_rows(store.active, keep=current)
            if tab_id not in essentials
            and (tab_id == current or man.state(tab_id) == "loaded")]
    if not rows:
        if any(tab_id not in essentials
               for tab_id in store.visible_rows(store.active)):
            raise qb.CommandError("No tab of this space is awake: Ctrl+Alt+j/k "
                                  "and Enter open a sleeping one.")
        raise qb.CommandError("This space has no tabs (only Essentials).")
    if current in rows:
        if len(rows) == 1:
            qb.info("No other tab of this space is awake (Ctrl+Alt+j/k and "
                    "Enter open a sleeping one).")
            return
        index = (rows.index(current) + step) % len(rows)
    else:
        index = 0 if step > 0 else len(rows) - 1
    with _errors():
        man.select(rows[index])


def _tree(win_id):
    """The sidebar's tree for the keyboard's cursor (the sidebar shown)."""
    man = _manager(win_id)
    if not man.host.shown():
        man.host.set_shown(True)
    man.host.bar.flush()
    return man.host.bar.tree


def _elsewhere(win_id, command):
    """In a window without the workspaces (a private one): run qutebrowser's
    own command instead, and say so (True)."""
    app = qb.state().hooks
    man = app.manager if app is not None else None
    if man is not None and qb.win_id(man.win) == win_id:
        return False
    qb.run_in(win_id, command)
    return True


def _manager(win_id=None):
    app = qb.state().hooks
    man = app.manager if app is not None else None
    if man is None:
        raise qb.CommandError("The workspaces aren't running: they start with "
                              "the first normal (not private) window.")
    if win_id is not None and qb.win_id(man.win) != win_id:
        raise qb.CommandError("The workspaces are in another window "
                              f"(window {qb.win_id(man.win)}).")
    man.flush()
    return man


def _current(man):
    tab_id = man.current_id()
    if tab_id is None:
        raise qb.CommandError("No tab is selected.")
    return tab_id


def _space(man, name):
    space = man.store.find_space(name)
    if space is None:
        raise qb.CommandError(f"There is no space {name!r}.")
    return space


def _folder(man, path):
    store = man.store
    if path:
        folder = store.folder_by_path(store.active, path)
        if folder is None:
            raise qb.CommandError(f"There is no folder {path!r} in this space.")
        return folder.id
    tab_id = man.current_id()
    rec = store.tabs.get(tab_id) if tab_id else None
    if rec is not None and rec.folder:
        return rec.folder
    raise qb.CommandError("This tab is in no folder: say which with --folder.")


def _container_id(man, name):
    identity = man.store.find_container(name)
    return identity["userContextId"] if identity else 0


def _tab_rows(man):
    """(key, tab id) for every tab, Essentials first; keys like "2/5"."""
    store = man.store
    rows = [(f"0/{n}", t) for n, t in enumerate(store.essentials, start=1)]
    for number, space in enumerate(store.spaces, start=1):
        rows += [(f"{number}/{n}", t) for n, t in
                 enumerate(store.space_tabs(space.uuid), start=1)]
    return rows


# --- completion ----------------------------------------------------------------

def _complete_spaces(*args, info):
    del args, info   # qutebrowser also passes the words typed before
    app = qb.state().hooks
    rows = []
    if app is not None and app.manager is not None:
        store = app.manager.store
        for number, space in enumerate(store.spaces, start=1):
            tabs = len(store.space_tabs(space.uuid))
            rows.append((space.name, f"{number}  {space.icon or ''}",
                         f"{tabs} tabs"))
    return qb.completion((40, 30, 30), [("Spaces", rows)])


def _complete_tabs(*args, info):
    del args, info   # qutebrowser also passes the words typed before
    app = qb.state().hooks
    rows = []
    if app is not None and app.manager is not None:
        man = app.manager
        for key, tab_id in _tab_rows(man):
            rows.append((key, man.title(tab_id),
                         f"{man.store.location(tab_id)} — {man.url(tab_id)}"))
    return qb.completion((8, 46, 46), [("Tabs in every space", rows)])


def _complete_folders(*args, info):
    del args, info   # qutebrowser also passes the words typed before
    app = qb.state().hooks
    rows = []
    if app is not None and app.manager is not None:
        store = app.manager.store
        for folder_id, folder in store.folders.items():
            if folder.space == store.active:
                rows.append((store.folder_path(folder_id),
                             f"{len(store.folder_tabs(folder_id))} tabs"))
    return qb.completion((60, 40, 0), [("Folders of this space",
                                        sorted(rows))])


def _complete_containers(*args, info):
    del args, info   # qutebrowser also passes the words typed before
    app = qb.state().hooks
    rows = [("temp", "a new temporary container: in memory only, gone with "
                     "its last tab")]
    if app is not None and app.manager is not None:
        store = app.manager.store
        rows += [(i["name"], i["color"]) for i in store.containers]
        for number in sorted(store.temporary_in_use()):
            count = sum(1 for t in store.tabs.values() if t.container == -number)
            rows.append((f"temp{number}", f"Temporary {number}: {count} tabs"))
    return qb.completion((50, 50, 0), [("Containers", rows)])


def _dns_count(man):
    """How many custom DNS entries there are, in words for a message."""
    count = route.hosts_entries(man.app.routes.hosts_file)
    if not count:
        return (" (no entry yet: the runner's \"Custom DNS: add an entry\", "
                f"or {man.app.routes.hosts_file} by hand)")
    return f" ({count} name{'s' if count != 1 else ''} in {man.app.routes.hosts_file})"


def _complete_routes(*args, info):
    del args, info   # qutebrowser also passes the words typed before
    app = qb.state().hooks
    rows = [("tor", "Tor"), ("dns", "custom DNS: the hosts file's entries"),
            ("off", "direct: no VPN, no Tor, no custom DNS")]
    if app is not None:
        rows += [(f"vpn:{name}", f"the VPN {name}.ovpn")
                 for name in route.vpn_names(app.routes.folder)]
    return qb.completion((40, 60, 0), [("Ways out", rows)])


def _complete_colors(*args, info):
    del args, info   # qutebrowser also passes the words typed before
    rows = [("none", "no color: Zen's plain dark")]
    for number, (rgb, _light) in enumerate(theme.PRESETS, start=1):
        rows.append((str(number), theme.hex_color(rgb)))
    return qb.completion((20, 80, 0), [("Zen's colors (or #rrggbb)", rows)])


def _color_flags(text, opacity, harmony, exact):
    """:ws-color's flags typed after the colors (qutebrowser takes them only
    before, as the colors are the rest of the line)."""
    words, rest = text.split(), []
    i = 0
    while i < len(words):
        word = words[i]
        if word in ("--opacity", "-o") and i + 1 < len(words):
            try:
                opacity = float(words[i + 1])
            except ValueError:
                raise ModelError(f"Not an opacity: {words[i + 1]!r}") from None
            i += 2
        elif word in ("--harmony", "-g") and i + 1 < len(words):
            if words[i + 1] not in theme.HARMONIES:
                raise ModelError("A harmony is one of "
                                 + ", ".join(sorted(theme.HARMONIES)) + ".")
            harmony = words[i + 1]
            i += 2
        elif word in ("--exact", "-e"):
            exact = True
            i += 1
        else:
            rest.append(word)
            i += 1
    return " ".join(rest), opacity, harmony, exact


def _sync(win_id):
    man = _manager(win_id)
    if man.sync is None:
        raise qb.CommandError("Sync with Zen isn't set up (the workspaces "
                              "module gives it its helper).")
    return man.sync


def _complete_join(*args, info):
    del args, info   # qutebrowser also passes the words typed before
    rows = [("qutebrowser", "send these spaces and tabs: they replace what "
             "the account has (nothing here changes)"),
            ("merge", "both go together, nothing is deleted; the account's "
             "copy wins where both have the same tab"),
            ("zen", "take the account's spaces: they replace these (the ones "
             "only here are deleted)")]
    return qb.completion((20, 80, 0), [("How to join Zen's sync", rows)])


def _complete_zen(*args, info):
    del args, info   # qutebrowser also passes the words typed before
    try:
        found = zen.profiles()
    except Exception:  # noqa: BLE001 - a completion never fails loudly
        found = []
    rows = [(p["name"], p["path"]) for p in found]
    return qb.completion((30, 70, 0), [("Zen profiles (last used first)",
                                        rows)])


# --- the commands ----------------------------------------------------------------

def register():  # noqa: C901 - one nested function per command
    """Register the commands with qutebrowser (once per process)."""
    win = qb.Value.win_id
    cnt = qb.Value.count

    @qb.register(name="ws-switch", maxsplit=0)
    @qb.argument("name", completion=_complete_spaces)
    @qb.argument("win_id", value=win)
    def ws_switch(name: str, win_id: int) -> None:
        """Show another space.

        Args:
            name: The space's name, number (from 1) or the start of its name.
        """
        man = _manager(win_id)
        with _errors():
            man.switch(_space(man, name).uuid)

    @qb.register(name="ws-next")
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_next(win_id: int, count: int = 1) -> None:
        """Show the next space (after the last: the first)."""
        _manager(win_id).switch_by(count)

    @qb.register(name="ws-prev")
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_prev(win_id: int, count: int = 1) -> None:
        """Show the previous space (before the first: the last)."""
        _manager(win_id).switch_by(-count)

    @qb.register(name="ws-focus")
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_focus(index: int = None, win_id: int = None,
                 count: int = None) -> None:
        """Show the space with this number (from 1; -1 is the last).

        Args:
            index: The space's number.
            count: The space's number (over index).
        """
        man = _manager(win_id)
        number = count if count is not None else index
        spaces = man.store.spaces
        if number is None:
            raise qb.CommandError("Say which space: :ws-focus 2")
        if number < 0:
            number = len(spaces) + number + 1
        if not 1 <= number <= len(spaces):
            raise qb.CommandError(f"There is no space {number}.")
        man.switch(spaces[number - 1].uuid)

    @qb.register(name="ws-tab-next")
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_tab_next(win_id: int, count: int = 1) -> None:
        """Select the next awake tab shown (not a sleeping one or an Essential; after the last: the first)."""
        if not _elsewhere(win_id, f"cmd-run-with-count {count} tab-next"):
            _step_tab(_manager(win_id), count)

    @qb.register(name="ws-tab-prev")
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_tab_prev(win_id: int, count: int = 1) -> None:
        """Select the previous awake tab shown (not a sleeping one or an Essential; before the first: the last)."""
        if not _elsewhere(win_id, f"cmd-run-with-count {count} tab-prev"):
            _step_tab(_manager(win_id), -count)

    @qb.register(name="ws-tab-recent")
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_tab_recent(win_id: int, count: int = 1, *, back: bool = False) -> None:
        """Select the tab used before this one, as Ctrl+Tab does in Zen.

        While Ctrl is held, each press goes one further back through the tabs
        used last; letting go of Ctrl stays on that tab. Awake tabs of the
        space shown and the Essentials only.

        Args:
            back: Go the other way (Ctrl+Shift+Tab): forward again, or from
                  the start the tab used longest ago.
            count: How many tabs on.
        """
        if _elsewhere(win_id, "tab-focus last"):
            return   # a window without the workspaces (a private one): qutebrowser's own
        man = _manager(win_id)
        with _errors():
            man.cycle_recent(-count if back else count)

    @qb.register(name="ws-essential")
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_essential(index: int = None, win_id: int = None,
                     count: int = None) -> None:
        """Select the Essential with this number (from 1; -1 is the last).

        Args:
            index: The Essential's number, left to right.
            count: The Essential's number (over index).
        """
        man = _manager(win_id)
        number = count if count is not None else index
        essentials = man.store.essentials
        if number is None:
            raise qb.CommandError("Say which Essential: :ws-essential 2")
        if not essentials:
            raise qb.CommandError("There are no Essentials yet (Alt+Shift+P adds this tab).")
        if number < 0:
            number = len(essentials) + number + 1
        if not 1 <= number <= len(essentials):
            raise qb.CommandError(f"There is no Essential {number}.")
        with _errors():
            man.select(essentials[number - 1])

    @qb.register(name="ws-cursor-next")
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_cursor_next(win_id: int, count: int = 1) -> None:
        """Move the sidebar's marked row down, without opening anything."""
        _tree(win_id).move_cursor(count)

    @qb.register(name="ws-cursor-prev")
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_cursor_prev(win_id: int, count: int = 1) -> None:
        """Move the sidebar's marked row up, without opening anything."""
        _tree(win_id).move_cursor(-count)

    @qb.register(name="ws-cursor-open")
    @qb.argument("win_id", value=win)
    def ws_cursor_open(win_id: int) -> None:
        """Do what a click on the marked row does: select its tab, open or
        close its folder, or open a new tab."""
        if not _tree(win_id).open_cursor():
            raise qb.CommandError("No row is marked: Ctrl+Alt+j/k mark one.")

    @qb.register(name="ws-new", maxsplit=0)
    @qb.argument("win_id", value=win)
    def ws_new(name: str = "", win_id: int = None, *, icon: str = None,
               container: str = None) -> None:
        """Make a new space after this one and show it.

        Args:
            name: Its name.
            icon: An emoji or letter for it.
            container: The container its new tabs open in (temp: a new temporary one each).
        """
        man = _manager(win_id)
        with _errors():
            man.new_space(name or f"Space {len(man.store.spaces) + 1}",
                          icon=icon, container=_container_id(man, container))

    @qb.register(name="ws-rename", maxsplit=0)
    @qb.argument("win_id", value=win)
    def ws_rename(name: str, win_id: int) -> None:
        """Rename the space shown.

        Args:
            name: Its new name.
        """
        man = _manager(win_id)
        man.edit_space(man.store.active, name=name)

    @qb.register(name="ws-icon")
    @qb.argument("win_id", value=win)
    def ws_icon(icon: str = "", win_id: int = None) -> None:
        """Set the icon of the space shown (none given: no icon).

        Args:
            icon: An emoji or a letter.
        """
        man = _manager(win_id)
        man.edit_space(man.store.active, icon=icon)

    @qb.register(name="ws-container", maxsplit=0)
    @qb.argument("name", completion=_complete_containers)
    @qb.argument("win_id", value=win)
    def ws_container(name: str = "temp", win_id: int = None) -> None:
        """Set the container new tabs of the space shown open in.

        Args:
            name: The container's name, or temp: a new temporary one for each
                  new tab (as with no container).
        """
        man = _manager(win_id)
        with _errors():
            man.edit_space(man.store.active,
                           container=_container_id(man, name))

    @qb.register(name="ws-color", maxsplit=0)
    @qb.argument("colors", completion=_complete_colors)
    @qb.argument("harmony", flag="g", choices=sorted(theme.HARMONIES))
    @qb.argument("win_id", value=win)
    def ws_color(colors: str = "", win_id: int = None, *, opacity: float = None,
                 harmony: str = None, exact: bool = False) -> None:
        """Set the colors of the space shown, as Zen's theme picker does.

        The sidebar and the window take them (a gradient for two or three);
        right click on the space's name has them too.

        Args:
            colors: Zen's color numbers (1-27, see the completion), #rrggbb
                    or rgb(r, g, b), up to three; none: no color. Nothing:
                    keep them (to change --opacity only).
            opacity: How strong the colors are, 0.25 to 0.8 (Zen's slider).
            harmony: Add the colors of a harmony to the first one, as Zen's
                     picker does (analogous: two neighbours).
            exact: Paint the colors exactly as given (Zen's custom colors),
                   not over the dark base at the opacity.
        """
        man = _manager(win_id)
        space = man.store.active_space
        old = space.theme if isinstance(space.theme, dict) else {}
        with _errors():
            colors, opacity, harmony, exact = _color_flags(colors, opacity,
                                                           harmony, exact)
            if not colors.strip() and opacity is None and harmony is None:
                raise ModelError("Say which colors (or --opacity).")
            strength = opacity if opacity is not None else theme.opacity_of(old)
            if colors.strip():
                try:
                    picked = theme.parse_colors(colors)
                except ValueError as e:
                    raise ModelError(str(e)) from None
            else:
                picked = [(theme.parse_color(e["c"]), e.get("lightness"))
                          for e in theme.colors_of(old)
                          if theme.parse_color(e["c"])]
            algorithm = "floating"
            if harmony and picked:
                picked = picked[:1] + [(rgb, None) for rgb in
                                       theme.harmony(picked[0][0], harmony)]
                algorithm = harmony
            if not colors.strip() and not harmony and opacity is not None:
                new = theme.with_opacity(old, strength)
            else:
                made = [theme.hex_color(rgb) if exact else rgb
                        for rgb, _light in picked]
                new = theme.make_theme(made, opacity=strength,
                                       algorithm=algorithm,
                                       lightness=picked[0][1] if picked else None)
            man.set_theme(space.uuid, new)

    @qb.register(name="ws-move")
    @qb.argument("direction", choices=["+", "-"])
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_move(direction: str, win_id: int, count: int = 1) -> None:
        """Move the space shown left (-) or right (+) among the spaces.

        Args:
            direction: + or -.
        """
        man = _manager(win_id)
        man.move_space(man.store.active, count if direction == "+" else -count)

    @qb.register(name="ws-delete")
    @qb.argument("win_id", value=win)
    def ws_delete(win_id: int, *, force: bool = False) -> None:
        """Delete the space shown, with its tabs and folders.

        Args:
            force: Don't ask first.
        """
        man = _manager(win_id)
        space = man.store.active_space

        def delete():
            try:
                man.delete_space(space.uuid)
            except ModelError as e:
                qb.error(str(e))
        if force:
            delete()
        else:
            qb.confirm(f"Delete the space {space.name!r} and its "
                       f"{len(man.store.space_tabs(space.uuid))} tabs?", delete)

    @qb.register(name="ws-clear")
    @qb.argument("win_id", value=win)
    def ws_clear(win_id: int) -> None:
        """Close every normal tab of the space shown (pinned ones stay)."""
        _manager(win_id).clear_space()

    @qb.register(name="ws-tab-select", maxsplit=0)
    @qb.argument("text", completion=_complete_tabs)
    @qb.argument("win_id", value=win)
    def ws_tab_select(text: str, win_id: int) -> None:
        """Go to a tab in any space, loaded or not.

        Args:
            text: A tab from the list (space/number), or words of its title or address.
        """
        man = _manager(win_id)
        rows = _tab_rows(man)
        for key, tab_id in rows:
            if key == text.strip():
                man.select(tab_id)
                return
        words = text.lower().split()
        hits = [t for _, t in rows
                if all(w in (man.title(t) + " " + man.url(t)).lower()
                       for w in words)]
        if not hits:
            raise qb.CommandError(f"No tab matches {text!r}.")
        here = [t for t in hits if t in man.store.essentials
                or man.store.tabs[t].space == man.store.active]
        man.select((here or hits)[0])

    @qb.register(name="ws-tab-move")
    @qb.argument("direction", choices=["+", "-"])
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_tab_move(direction: str, win_id: int, count: int = None) -> None:
        """Move the selected tab a row down (+) or up (-) the sidebar.

        From the top normal tab up into the pinned tabs (pinned then), row by
        row through them, into an open folder and out of it, and from the last
        pinned row down into the normal tabs again (Alt+Shift+J / K).

        Args:
            direction: + for down, - for up.
            count: How many rows.
        """
        man = _manager(win_id)
        tab_id = _current(man)
        with _errors():
            for _ in range(count or 1):
                if not man.step_tab(tab_id, up=direction == "-"):
                    break

    @qb.register(name="ws-tab-pin")
    @qb.argument("win_id", value=win)
    def ws_tab_pin(win_id: int) -> None:
        """Pin or unpin the selected tab in its space (:tab-pin does the same)."""
        man = _manager(win_id)
        with _errors():
            man.toggle_pin(_current(man))

    @qb.register(name="ws-tab-essential")
    @qb.argument("win_id", value=win)
    def ws_tab_essential(win_id: int) -> None:
        """Add the selected tab to the Essentials, or take it out."""
        man = _manager(win_id)
        tab_id = _current(man)
        with _errors():
            man.set_essential(tab_id, not man.store.tabs[tab_id].essential)

    @qb.register(name="ws-tab-folder", maxsplit=0)
    @qb.argument("path", completion=_complete_folders)
    @qb.argument("win_id", value=win)
    def ws_tab_folder(path: str = "", win_id: int = None) -> None:
        """Pin the selected tab into a folder (made when missing).

        Args:
            path: The folder, with / between levels (Work/Docs); none: loose.
        """
        man = _manager(win_id)
        with _errors():
            man.to_folder(_current(man), path)

    @qb.register(name="ws-tab-space", maxsplit=0)
    @qb.argument("name", completion=_complete_spaces)
    @qb.argument("win_id", value=win)
    @qb.argument("count", value=cnt)
    def ws_tab_space(name: str, win_id: int, *, follow: bool = False,
                     count: int = None) -> None:
        """Move the selected tab to another space.

        Ctrl+Alt+Shift+J / K move it to the previous / next space and go
        along (ws-tab-space --follow - / +), as Hyprland moves a window.

        Args:
            name: The space's name or number; + or - for the next or the
                  previous one (after the last: the first).
            follow: Show that space too.
            count: With + or -: how many spaces on.
        """
        man = _manager(win_id)
        with _errors():
            if name.strip() in ("+", "-"):
                step = count or 1
                man.to_space_by(_current(man),
                                step if name.strip() == "+" else -step,
                                follow=follow)
            else:
                man.to_space(_current(man), _space(man, name).uuid,
                             follow=follow)

    @qb.register(name="ws-tab-container", maxsplit=0)
    @qb.argument("name", completion=_complete_containers)
    @qb.argument("win_id", value=win)
    def ws_tab_container(name: str = "temp", win_id: int = None) -> None:
        """Open the selected tab again in another container.

        Args:
            name: The container's name, or temp (a new temporary one).
        """
        man = _manager(win_id)
        with _errors():
            man.set_container(_current(man), _container_id(man, name))

    @qb.register(name="ws-tab-rename", maxsplit=0)
    @qb.argument("win_id", value=win)
    def ws_tab_rename(name: str = "", win_id: int = None) -> None:
        """Give the selected tab its own name (none given: the page's again).

        Args:
            name: The name.
        """
        man = _manager(win_id)
        with _errors():
            man.rename_tab(_current(man), name)

    @qb.register(name="ws-tab-reset")
    @qb.argument("win_id", value=win)
    def ws_tab_reset(win_id: int) -> None:
        """Take the selected pinned tab back to the page it was pinned on."""
        man = _manager(win_id)
        with _errors():
            man.reset_pin(_current(man))

    @qb.register(name="ws-tab-replace-pin")
    @qb.argument("win_id", value=win)
    def ws_tab_replace_pin(win_id: int) -> None:
        """Make the page the selected pinned tab is on its pinned page."""
        man = _manager(win_id)
        with _errors():
            man.replace_pin(_current(man))

    @qb.register(name="ws-tab-unload")
    @qb.argument("win_id", value=win)
    def ws_tab_unload(win_id: int) -> None:
        """Free the selected tab's page; it stays in the sidebar, unloaded."""
        man = _manager(win_id)
        with _errors():
            man.unload(_current(man))

    @qb.register(name="ws-folder-new", maxsplit=0)
    @qb.argument("win_id", value=win)
    def ws_folder_new(name: str, win_id: int, *, parent: str = None,
                      with_tab: bool = False) -> None:
        """Make a folder among the pinned tabs of the space shown.

        Args:
            name: Its name.
            parent: The folder to make it in (Work/Docs).
            with_tab: Move the selected tab into it.
        """
        man = _manager(win_id)
        with _errors():
            parent_id = _folder(man, parent) if parent else None
            man.new_folder(name, parent=parent_id,
                           with_tab=_current(man) if with_tab else None)

    @qb.register(name="ws-folder-rename", maxsplit=0)
    @qb.argument("win_id", value=win)
    def ws_folder_rename(name: str, win_id: int, *, folder: str = None) -> None:
        """Rename a folder (the selected tab's, or --folder).

        Args:
            name: Its new name.
            folder: The folder (Work/Docs).
        """
        man = _manager(win_id)
        with _errors():
            man.edit_folder(_folder(man, folder), name=name)

    @qb.register(name="ws-folder-icon")
    @qb.argument("win_id", value=win)
    def ws_folder_icon(icon: str = "", win_id: int = None, *,
                       folder: str = None) -> None:
        """Set a folder's icon (none given: the folder icon).

        Args:
            icon: An emoji or a letter.
            folder: The folder (Work/Docs).
        """
        man = _manager(win_id)
        with _errors():
            man.edit_folder(_folder(man, folder), icon=icon)

    @qb.register(name="ws-folder-toggle")
    @qb.argument("win_id", value=win)
    def ws_folder_toggle(win_id: int, *, folder: str = None) -> None:
        """Open or close a folder (the selected tab's, or --folder).

        Args:
            folder: The folder (Work/Docs).
        """
        man = _manager(win_id)
        with _errors():
            man.toggle_folder(_folder(man, folder))

    @qb.register(name="ws-folder-collapse-all")
    @qb.argument("win_id", value=win)
    def ws_folder_collapse_all(win_id: int) -> None:
        """Close every folder of the space shown."""
        _manager(win_id).collapse_all()

    @qb.register(name="ws-folder-unpack")
    @qb.argument("win_id", value=win)
    def ws_folder_unpack(win_id: int, *, folder: str = None) -> None:
        """Remove a folder, keeping its tabs where it was.

        Args:
            folder: The folder (Work/Docs); without it, the selected tab's.
        """
        man = _manager(win_id)
        with _errors():
            man.unpack_folder(_folder(man, folder))

    @qb.register(name="ws-folder-delete")
    @qb.argument("force", flag="y")   # -f is --folder
    @qb.argument("win_id", value=win)
    def ws_folder_delete(win_id: int, *, folder: str = None,
                         force: bool = False) -> None:
        """Delete a folder with its tabs and subfolders.

        Args:
            folder: The folder (Work/Docs); without it, the selected tab's.
            force: Don't ask first.
        """
        man = _manager(win_id)
        with _errors():
            folder_id = _folder(man, folder)
        name = man.store.folders[folder_id].name
        count = len(man.store.folder_tabs(folder_id))

        def delete():
            try:
                man.delete_folder(folder_id)
            except ModelError as e:
                qb.error(str(e))
        if force:
            delete()
        else:
            qb.confirm(f"Delete the folder {name!r} and its {count} tabs?",
                       delete)

    @qb.register(name="ws-open", maxsplit=1)
    @qb.argument("container", completion=_complete_containers)
    @qb.argument("text", completion=qb.url_completion)
    @qb.argument("win_id", value=win)
    def ws_open(container: str, text: str = "", win_id: int = None, *,
                bg: bool = False) -> None:
        """Open an address or a search in a new tab, in a container.

        Args:
            container: The container's name or number, or temp (a new temporary one).
            text: The address, or words to search for; nothing: the start page.
            bg: Open it in the background.
        """
        man = _manager(win_id)
        with _errors():
            man.open_in_container(text, _container_id(man, container),
                                  background=bg)

    @qb.register(name="ws-container-new", maxsplit=0)
    @qb.argument("color", choices=list(model.CONTAINER_COLORS))
    @qb.argument("win_id", value=win)
    def ws_container_new(name: str, win_id: int, *, color: str = "blue",
                         icon: str = "fingerprint") -> None:
        """Make a container: tabs in it have their own cookies and logins.

        Args:
            name: Its name.
            color: Its color.
            icon: Its icon's name (as in Firefox: fingerprint, briefcase, …).
        """
        man = _manager(win_id)
        with _errors():
            man.new_container(name, color, icon)
        qb.info(f"Made the container {name!r}: :ws-container or "
                ":ws-tab-container use it.")

    @qb.register(name="ws-container-rename", maxsplit=0)
    @qb.argument("win_id", value=win)
    def ws_container_rename(name: str, win_id: int, *,
                            container: str = None) -> None:
        """Rename a container.

        Args:
            name: Its new name.
            container: The container to rename (required).
        """
        man = _manager(win_id)
        with _errors():
            if not container:
                raise ModelError("Say which container: --container NAME.")
            man.rename_container(_container_id(man, container), name)

    @qb.register(name="ws-container-delete", maxsplit=0)
    @qb.argument("name", completion=_complete_containers)
    @qb.argument("win_id", value=win)
    def ws_container_delete(name: str, win_id: int, *,
                            wipe: bool = False) -> None:
        """Delete a container; its tabs open again in temporary ones.

        Args:
            name: The container.
            wipe: Also delete its cookies and site data (at the next start).
        """
        man = _manager(win_id)
        with _errors():
            container = _container_id(man, name)
            if not container:
                raise ModelError("Say which container to delete.")
            man.delete_container(container, wipe=wipe)

    @qb.register(name="ws-tab-route", maxsplit=0)
    @qb.argument("way", completion=_complete_routes)
    @qb.argument("win_id", value=win)
    def ws_tab_route(way: str, win_id: int = None) -> None:
        """Send the selected tab through a VPN, Tor or custom DNS, or direct again.

        It opens again in a temporary container that goes that way; the tabs
        it opens go that way too. The sidebar marks it.

        Args:
            way: tor, vpn:NAME (NAME.ovpn in the VPN folder), dns (the
                 hosts file's entries), or off.
        """
        man = _manager(win_id)
        with _errors():
            done = man.set_route(_current(man), way)
        if done == route.DIRECT:
            qb.info("This tab goes direct again.")
        elif done == route.DNS:
            qb.info("This tab uses custom DNS now" + _dns_count(man) + ".")
        else:
            qb.info(f"This tab goes through {route.describe(done)} now"
                    + ("" if man.app.routes.state(done)[0] == "up"
                       else " (connecting…)") + ".")

    @qb.register(name="ws-route", maxsplit=0)
    @qb.argument("way", completion=_complete_routes)
    @qb.argument("only", choices=["vpn", "tor", "dns"])
    @qb.argument("win_id", value=win)
    def ws_route(way: str = "", win_id: int = None, *,
                 only: str = None) -> None:
        """Send all of qutebrowser through a VPN, Tor or custom DNS, or direct again.

        Tabs with a way of their own (:ws-tab-route) keep theirs. Without a
        way: say where everything goes now.

        Args:
            way: tor, vpn:NAME (NAME.ovpn in the VPN folder), dns (the
                 hosts file's entries), or off.
            only: With off: only when that (vpn, tor or dns) is on.
        """
        man = _manager(win_id)
        if not way.strip():
            qb.info(man.route_summary())
            return
        with _errors():
            done = man.set_route_all(way, only=only)
        if done == route.DIRECT:
            qb.info("qutebrowser goes direct again (tabs with their own "
                    "VPN, Tor or custom DNS keep it).")
        elif done == route.DNS:
            qb.info("All of qutebrowser uses custom DNS now" + _dns_count(man) + ".")
        else:
            qb.info(f"All of qutebrowser goes through {route.describe(done)} now"
                    + ("" if man.app.routes.state(done)[0] == "up"
                       else " (connecting…)") + ".")

    @qb.register(name="ws-sidebar")
    @qb.argument("action", choices=["show", "hide", "toggle"])
    @qb.argument("win_id", value=win)
    def ws_sidebar(action: str = "toggle", win_id: int = None) -> None:
        """Show or hide the sidebar.

        Args:
            action: show, hide or toggle.
        """
        host = _manager(win_id).host
        host.set_shown({"show": True, "hide": False}.get(
            action, not host.shown()))

    @qb.register(name="ws-save")
    @qb.argument("win_id", value=win)
    def ws_save(win_id: int) -> None:
        """Save the workspaces now (they save themselves a moment after a change)."""
        man = _manager(win_id)
        man.save_now()
        qb.info(f"Saved the workspaces to {man.app.file.path}")

    @qb.register(name="ws-import-zen", maxsplit=0)
    @qb.argument("profile", completion=_complete_zen)
    @qb.argument("win_id", value=win)
    def ws_import_zen(profile: str = "", win_id: int = None) -> None:
        """Bring spaces, folders, pinned tabs and containers over from Zen.

        Spaces brought over before are replaced, so it can be run again.

        Args:
            profile: The Zen profile (its name or folder); none: the last used.
        """
        man = _manager(win_id)
        with _errors():
            found, counts = man.import_zen(profile or None)
        qb.info("From Zen ({}): {} new spaces, {} replaced, {} folders, "
                "{} tabs, {} new containers.".format(
                    found["name"], counts["spaces"], counts["replaced"],
                    counts["folders"], counts["tabs"], counts["containers"]))

    @qb.register(name="ws-sync")
    @qb.argument("win_id", value=win)
    def ws_sync(win_id: int) -> None:
        """Sync the spaces with Zen now (or say why it doesn't)."""
        _sync(win_id).sync(manual=True)

    @qb.register(name="ws-sync-login")
    @qb.argument("win_id", value=win)
    def ws_sync_login(win_id: int) -> None:
        """Sign in to the Mozilla account Zen syncs with.

        Mozilla's own sign-in page opens in a private window; this program
        never sees the password.
        """
        _sync(win_id).login()

    @qb.register(name="ws-sync-join")
    @qb.argument("mode", completion=_complete_join)
    @qb.argument("win_id", value=win)
    def ws_sync_join(mode: str = "qutebrowser", win_id: int = None) -> None:
        """Start syncing with Zen (once, after signing in).

        Args:
            mode: qutebrowser (the default): these spaces and tabs replace
                  the account's; merge: both go together, nothing is
                  deleted; zen: the account's replace these.
        """
        with _errors():
            _sync(win_id).join(mode.strip().lower() or "qutebrowser")

    @qb.register(name="ws-sync-logout")
    @qb.argument("win_id", value=win)
    def ws_sync_logout(win_id: int) -> None:
        """Stop syncing with Zen and sign out (the spaces here stay)."""
        _sync(win_id).logout()

    del ws_sync, ws_sync_login, ws_sync_join, ws_sync_logout
    del ws_switch, ws_next, ws_prev, ws_focus, ws_new, ws_rename, ws_icon
    del ws_container, ws_move, ws_delete, ws_clear, ws_tab_select, ws_tab_pin
    del ws_tab_essential, ws_tab_folder, ws_tab_space, ws_tab_container
    del ws_tab_rename, ws_tab_reset, ws_tab_replace_pin, ws_tab_unload
    del ws_folder_new, ws_folder_rename, ws_folder_icon, ws_folder_toggle
    del ws_folder_collapse_all, ws_folder_unpack, ws_folder_delete
    del ws_open, ws_container_new, ws_container_rename, ws_container_delete
    del ws_tab_route, ws_route, ws_sidebar, ws_save, ws_import_zen
