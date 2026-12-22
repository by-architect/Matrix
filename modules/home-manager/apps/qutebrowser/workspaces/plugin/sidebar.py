"""The sidebar, drawn like Zen's, and the window around the page.

  ┌───────────────────────┐
  │ ≡  ◫          ‹  ›  ⟳ │  menu, hide the sidebar; back, forward, reload
  │ ( example.org       ⧉)│  the site (a click edits the address; ⧉ copies)
  │ [e] [e] [e] [e]       │  Essentials: the same in every space
  │ 🏠  Home  ●        ⋯  │  the space shown, its container's color
  │ 📁 Reading            │  pinned tabs, in folders and subfolders
  │      An article    🛡 │  (🛡: a VPN; an onion: Tor; a globe: custom DNS)
  │   Mail                │
  │ ─────────────── Clear │  normal tabs below the line
  │ ＋ New Tab            │
  │   A normal tab     ×  │
  │      • 🏠 💼 •     ＋ │  the spaces: click one to show it
  └───────────────────────┘

The sizes and colors are Zen's (src/zen: vertical-tabs.css, zen-theme.css,
zen-workspaces.css, zen-folders.css, zen-omnibox.css; its squircle corners
of 14px drawn as 11px round ones). The window takes the space's colors
(theme.py: Zen's gradient, from the space's theme) behind the sidebar and
around the page, which sits inset under a shadow with rounded corners;
qutebrowser's status bar takes them too, and its address moves up here
while the sidebar is shown. A space with no tab selected shows its empty
page there (EmptyPage): the window's colors through a pane, as Zen's.

Mouse and touchpad, as in Zen: a click selects a tab or opens/closes a
folder, the × (the - on a pinned tab) closes a tab (a pinned one is unloaded
and goes back to its pinned page), a middle click closes, a right click
opens a menu, tabs and folders move by drag and drop (onto a folder: into
it; onto the Essentials, or a space's button: there). A sideways swipe over
the sidebar follows the fingers and shows the space beside; so do the tilt
wheel, Ctrl+wheel, the wheel over the spaces, and the mouse's back/forward
buttons over the sidebar. From the keyboard, Ctrl+Alt+j/k move a marked row
(the cursor) up and down, sleeping tabs and folders too; Ctrl+Alt+Enter then
does what a click would (:ws-cursor-*). Names and icons are typed into
qutebrowser's own prompt; nothing here takes the keyboard focus, so
qutebrowser's keys keep working.
"""

import functools
import json
import math
import time

from qutebrowser.qt.core import (QByteArray, QElapsedTimer, QEvent, QMimeData,
                                 QObject, QPoint, QPointF, QRect, QRectF,
                                 QSize, Qt, QTimer, pyqtSignal)
from qutebrowser.qt.gui import (QBrush, QColor, QCursor, QFont,
                                QFontMetrics, QIcon, QImage, QLinearGradient,
                                QPainter, QPainterPath, QPen, QPixmap)
from qutebrowser.qt.widgets import (QAbstractItemView, QHBoxLayout, QLabel,
                                    QListView, QListWidget, QListWidgetItem,
                                    QMenu, QSizePolicy, QSplitter, QStyle,
                                    QStyledItemDelegate, QToolButton,
                                    QTreeWidget, QTreeWidgetItem, QVBoxLayout,
                                    QWidget)

from . import icons, model, qb, route, theme, zen_folder
from .model import ModelError

MIME = "application/x-qutebrowser-workspaces-item"
ID_ROLE = Qt.ItemDataRole.UserRole + 1
KIND_ROLE = Qt.ItemDataRole.UserRole + 2
CURRENT_ROLE = Qt.ItemDataRole.UserRole + 3
CONTAINER_ROLE = Qt.ItemDataRole.UserRole + 4
CURSOR_ROLE = Qt.ItemDataRole.UserRole + 5
ROUTE_ROLE = Qt.ItemDataRole.UserRole + 6

# A tab's VPN or Tor mark: its color says how the way is doing.
ROUTE_UP = {"vpn": "#51cd00", "tor": "#af51f5", "dns": "#3fa9f5"}
ROUTE_STARTING = "#ffcb00"
ROUTE_FAILED = "#ff613d"

# Zen's sizes (px).
PAD = 5               # the sidebar's padding; also the gap to the page
GAP = 8               # around the page: --zen-element-separation
PAGE_RADIUS = 4       # the page's corners on Linux
RADIUS = 11           # rows, the address field, Essentials: 14px squircle
BUTTON_RADIUS = 6     # buttons: 8px squircle
ROW = 40              # a tab row: 36px and 2px above and below
INSET = 2             # a row's background inside it
INDENT = 14           # a folder's tabs
CAP = 31              # a pinned tab's icon cap (the way back to its page)
ICON = 16             # favicons
TOP_ROW = 36          # the buttons over the address
BUTTON = 28
FIELD_ROW = 37        # the address
FIELD_H = 32
HEADER = 44           # the space's name
SEPARATOR = 22
TILE_CELL = 52        # an Essential: 46px tiles, 6px apart
TILE_INSET = 3
SPACE_BUTTON = 30
SWITCH_MS = 250       # the slide when the space changes
SWIPE_COMMIT = 0.25   # of the sidebar's width, to change the space
TILT = 70             # pixels a tilt wheel's notch counts for

ICON_CHOICES = ["🏠", "💼", "🎮", "📚", "🎵", "🎬", "🛒", "💬", "📰", "🧪",
                "💻", "🔧", "🌍", "❤️", "⭐", "📁", "🔒", "💰", "✈️", "🍳",
                "🎨", "📷", "🐧", "🚀"]
INTENSITIES = [(0.25, "Faint"), (0.35, "Light"), (0.5, "Medium (Zen's)"),
               (0.65, "Strong"), (0.8, "Full")]


# --- small helpers ------------------------------------------------------------------

def guarded(paint):
    """A paint method that never raises: qutebrowser takes an exception
    while Qt paints for a crash. The error goes to the log instead."""
    @functools.wraps(paint)
    def run(self, *args):
        # A delegate paints with the view's painter: its state comes back.
        painter = args[0] if args and isinstance(args[0], QPainter) else None
        if painter is not None:
            painter.save()
        try:
            return paint(self, *args)
        except Exception:  # noqa: BLE001 - logged, the rest keeps working
            qb.log_error(f"workspaces: drawing {type(self).__name__} failed")
            return None
        finally:
            if painter is not None:
                painter.restore()
    return run


def show_icon(icon):
    """An icon fit to show as text: an emoji or letters, not Zen's chrome:// images."""
    if not icon or "/" in icon or ":" in icon:
        return ""
    return icon


def space_label(space):
    return show_icon(space.icon) or (space.name[:1].upper() or "?")


def container_tip(store, container):
    """A container in words, for a tooltip; "" for none."""
    name = store.container_name(container)
    if name and container < 0:
        name += " (gone, with its cookies, when its last tab is)"
    return name


def space_container_tip(store, space):
    if space.temporary or not space.container:
        return "each new tab in a new temporary container"
    name = store.container_name(space.container)
    return f"new tabs in the {name} container" if name else ""


def container_color(store, container):
    identity = store.container(container) if container else None
    if identity is None:
        return None
    return model.COLOR_HEX.get(identity["color"], "#8f8f9d")


def route_mark(info):
    """(icon name, state) for a tab's way (Manager.route_info), or None."""
    if not info:
        return None
    return info["kind"], info["state"]


def route_color(mark, look):
    kind, state = mark
    if state == "failed":
        return ROUTE_FAILED
    if state == "starting":
        return ROUTE_STARTING
    if state == "up":
        return ROUTE_UP.get(kind, _hex(look.text))
    return _hex(look.dim)      # not started yet (a sleeping tab's way)


def route_tip(info):
    """A tab's way in words, for its tooltip."""
    if not info:
        return ""
    if info["kind"] == "dns":
        return "\nWith custom DNS" + ("" if info["own"] else " (all of qutebrowser)")
    state = {"up": "connected", "starting": "connecting…",
             "failed": "failed: " + (info.get("error") or "?"),
             "stopped": "starts when the tab loads"}.get(info["state"], info["state"])
    if info["kind"] == "tor" and info["state"] == "starting" and info.get("progress"):
        state += f" ({info['progress']}%)"
    whose = "" if info["own"] else " (all of qutebrowser)"
    return f"\nThrough {route.describe(info['way'])}{whose}: {state}"


def draw_route_mark(painter, rect, mark, look, ratio):
    pix = icons.pixmap(mark[0], route_color(mark, look), rect.width(), ratio)
    painter.drawPixmap(QPointF(rect.x(), rect.y()), pix)


def default_container(store, container):
    """Whether a tab's container is the one its space gives (Zen hides that
    line: zen.workspaces.hide-default-container-indicator)."""
    space = store.active_space
    if space.container and not space.temporary:
        return container == space.container
    return container is not None and container < 0


def _mime(item_id):
    data = QMimeData()
    data.setData(MIME, QByteArray(item_id.encode()))
    return data


def _dropped_id(event):
    data = event.mimeData()
    if not data.hasFormat(MIME):
        return None
    return bytes(data.data(MIME)).decode()


def _rgba(rgb, alpha=1.0):
    color = QColor(*[int(v) for v in rgb])
    color.setAlphaF(max(0.0, min(1.0, float(alpha))))
    return color


def _css(color):
    return "rgba(%d, %d, %d, %.3f)" % (color.red(), color.green(),
                                       color.blue(), color.alphaF())


def _hex(color):
    return color.name(QColor.NameFormat.HexArgb)


def _ratio(widget):
    try:
        return float(widget.devicePixelRatioF())
    except Exception:  # noqa: BLE001 - not shown yet
        return 1.0


def _font(weight=None, scale=1.0, pixel=None):
    font = qb.tab_font() or QFont()
    if pixel is not None:
        font.setPixelSize(pixel)
    elif scale != 1.0:
        if font.pointSizeF() > 0:
            font.setPointSizeF(font.pointSizeF() * scale)
        elif font.pixelSize() > 0:
            font.setPixelSize(max(1, int(round(font.pixelSize() * scale))))
    if weight is not None:
        font.setWeight(weight)
    return font


def _rounded(rect, radius):
    path = QPainterPath()
    path.addRoundedRect(QRectF(rect), radius, radius)
    return path


def space_pixmap(space, color, size, ratio):
    """The picture of a space's icon when it is one of Zen's, else None."""
    name = icons.zen_icon_name(space.icon)
    if name is None:
        return None
    return icons.zen_pixmap(name, color.name(), size, ratio)


_GRAY = {}


def _gray(pix):
    """A picture without its colors (Zen's grayscale(1) on other spaces)."""
    key = pix.cacheKey()
    if key in _GRAY:
        return _GRAY[key]
    if len(_GRAY) > 128:
        _GRAY.clear()
    _GRAY[key] = _grayed(pix)
    return _GRAY[key]


def _grayed(pix):
    image = pix.toImage().convertToFormat(QImage.Format.Format_ARGB32)
    for y in range(image.height()):
        for x in range(image.width()):
            c = image.pixelColor(x, y)
            if c.alpha():
                v = int(c.red() * 0.299 + c.green() * 0.587 + c.blue() * 0.114)
                image.setPixelColor(x, y, QColor(v, v, v, c.alpha()))
    out = QPixmap.fromImage(image)
    out.setDevicePixelRatio(pix.devicePixelRatio())
    return out


_EMOJI = {}


def emoji_pixmap(text, size, ratio, gray=False):
    """An emoji drawn at size px, (grayed), cached."""
    key = (text, size, ratio, gray)
    if key not in _EMOJI:
        side = int(math.ceil((size + 6) * ratio))
        pix = QPixmap(side, side)
        pix.fill(Qt.GlobalColor.transparent)
        pix.setDevicePixelRatio(ratio)
        p = QPainter(pix)
        p.setFont(_font(pixel=size))
        p.drawText(QRectF(0, 0, side / ratio, side / ratio),
                   Qt.AlignmentFlag.AlignCenter, text)
        p.end()
        _EMOJI[key] = _gray(pix) if gray else pix
    return _EMOJI[key]


def draw_space_icon(painter, rect, space, color, size, ratio, gray=False):
    """A space's icon centered in rect: Zen's picture, an emoji, or its first
    letter."""
    pix = space_pixmap(space, color, size, ratio)
    if pix is not None:
        painter.drawPixmap(QPointF(rect.x() + (rect.width() - size) / 2,
                                   rect.y() + (rect.height() - size) / 2),
                           _gray(pix) if gray else pix)
        return
    emoji = show_icon(space.icon)
    if emoji:
        pix = emoji_pixmap(emoji, size, ratio, gray)
        w = pix.width() / pix.devicePixelRatio()
        painter.drawPixmap(QPointF(rect.x() + (rect.width() - w) / 2,
                                   rect.y() + (rect.height() - w) / 2), pix)
        return
    painter.save()
    painter.setPen(color)
    painter.setFont(_font(QFont.Weight.DemiBold, pixel=size - 2))
    painter.drawText(QRectF(rect), Qt.AlignmentFlag.AlignCenter,
                     space_label(space))
    painter.restore()


# --- the colors ---------------------------------------------------------------------

class Look:

    """The colors of the window for the space shown (theme.palette), as Qt
    colors and brushes; the background is painted in window coordinates, so
    each widget's piece of it lines up."""

    def __init__(self, space):
        self.theme = space.theme if isinstance(space.theme, dict) else {}
        self.signature = json.dumps(self.theme, sort_keys=True, default=str)
        p = theme.palette(self.theme)
        self.palette = p
        self.dark = p["dark"]
        self.text = _rgba(p["text"], p["text_alpha"])
        self.text_solid = _rgba(p["text"])
        self.dim = _rgba(p["text"], p["text_alpha"] * 0.7)
        self.faint = _rgba(p["text"], p["text_alpha"] * 0.4)
        self.accent = _rgba(p["accent"])
        self.base = _rgba(p["base"])
        self.hover = _rgba(*p["hover"])
        self.pressed = _rgba(*p["pressed"])
        self.selected = _rgba(*p["selected"])
        self.shadow = _rgba(*p["shadow"])
        self.field = _rgba(*p["field"])
        self.field_hover = _rgba(*p["field_hover"])
        self.tile_hover = _rgba(*p["tile_hover"])
        self.essential = _rgba(*p["essential"])
        self.essential_hover = _rgba(*p["essential_hover"])
        self.line = _rgba(*p["line"])
        self.dot = _rgba(*p["dot"])
        self.folder = p["folder"]
        self.page_shadow = _rgba(*p["page_shadow"])
        self.menu = _rgba(p["menu"])
        self.icon = _rgba((255, 255, 255), 0.8) if self.dark else self.text
        self._brushes = {}

    def _brush(self, width, height):
        key = (width, height)
        if key in self._brushes:
            return self._brushes[key]
        paint = self.palette["toolbar"]
        if paint["kind"] == "solid":
            brushes = (QBrush(_rgba(paint["color"])), None)
        else:
            line = (theme.base_line(width, height) if paint["line"] == "base"
                    else theme.custom_line(width, height))
            grad = QLinearGradient(QPointF(*line[0]), QPointF(*line[1]))
            for pos, rgb in paint["stops"]:
                grad.setColorAt(pos, _rgba(rgb))
            overlay = None
            if paint.get("overlay"):
                over = QLinearGradient(QPointF(0, 0), QPointF(0, height))
                for j in range(theme.GRADIENT_STOPS):
                    t = j / (theme.GRADIENT_STOPS - 1)
                    over.setColorAt(t, _rgba(paint["overlay"],
                                             t * theme.OVERLAY_MAX_ALPHA))
                overlay = QBrush(over)
            brushes = (QBrush(grad), overlay)
        if len(self._brushes) > 8:
            self._brushes.clear()
        self._brushes[key] = brushes
        return brushes

    def fill(self, painter, widget, rect=None):
        """Paint the window's background over rect (widget coordinates)."""
        win = widget.window()
        offset = widget.mapTo(win, QPoint(0, 0))
        rect = QRect(rect) if rect is not None else widget.rect()
        brush, overlay = self._brush(max(1, win.width()), max(1, win.height()))
        painter.save()
        painter.translate(-offset.x(), -offset.y())
        target = rect.translated(offset)
        painter.fillRect(target, brush)
        if overlay is not None:
            painter.fillRect(target, overlay)
        painter.restore()

    def menu_css(self):
        hover = QColor(self.text_solid)
        hover.setAlphaF(0.10 if self.dark else 0.07)
        return f"""
QMenu {{
    background-color: {_css(self.menu)};
    color: {_css(self.text_solid)};
    border: 1px solid {_css(self.line)};
    border-radius: 10px;
    padding: 5px;
}}
QMenu::item {{
    padding: 6px 18px 6px 10px;
    border-radius: 6px;
    margin: 1px 1px;
    background: transparent;
}}
QMenu::item:selected {{ background-color: {_css(hover)}; }}
QMenu::item:disabled {{ color: {_css(self.dim)}; }}
QMenu::separator {{
    height: 1px;
    background: {_css(self.line)};
    margin: 4px 8px;
}}
QMenu::icon {{ padding-left: 6px; }}
"""

    def tooltip_css(self):
        return (f"QToolTip {{ background-color: {_css(self.menu)}; "
                f"color: {_css(self.text_solid)}; "
                f"border: 1px solid {_css(self.line)}; padding: 4px 6px; }}")


class StatusBarStyle:

    """qutebrowser's status bar in the space's colors and, in the sidebar's
    window while it is shown, without the parts the sidebar shows instead:
    the address, back/forward, the tab number, the loading bar (other
    windows, private ones too, keep theirs). The colors are set for this run
    only: config.py's own values come back with it."""

    def __init__(self, host):
        self.host = host
        self._trimmed = False

    def _bar(self):
        return qb.status_bar(self.host.manager.win)

    def apply(self, look, shown):
        bar = self._bar()
        try:
            if bar is not None:
                if shown:
                    qb.trim_statusbar(bar, True)
                    self._trimmed = True
                elif self._trimmed:
                    self._trimmed = False
                    qb.trim_statusbar(bar, False)
            bg = look.base.name()
            fg = look.text_solid.name()
            tinted = theme.hex_color(theme.blend(look.palette["accent"],
                                                 look.palette["base"], 28))
            for mode, color in (("normal", bg), ("command", bg),
                                ("insert", tinted), ("passthrough", tinted)):
                qb.set_option(f"colors.statusbar.{mode}.bg", color)
                qb.set_option(f"colors.statusbar.{mode}.fg", fg)
        except Exception:  # noqa: BLE001 - a setting qutebrowser won't take
            qb.log_error("workspaces: the status bar could not be styled")

    def drawn(self, bar):
        """qutebrowser drew the status bar's parts again."""
        if self.host.visible():
            qb.trim_statusbar(bar, True)
            self._trimmed = True


# --- the window around the page -----------------------------------------------------

class Corner(QWidget):

    """One rounded corner of the page: the background painted outside a
    quarter circle, over the page's corner."""

    def __init__(self, frame, which):
        super().__init__(frame)
        self.frame = frame
        self.which = which      # 0 top left, 1 top right, 2 bottom right, 3 bottom left
        self.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
        self.setAttribute(Qt.WidgetAttribute.WA_NoSystemBackground)

    @guarded
    def paintEvent(self, event):
        r = self.width()
        cx = r if self.which in (0, 3) else 0
        cy = r if self.which in (0, 1) else 0
        outside = QPainterPath()
        outside.addRect(QRectF(0, 0, r, r))
        circle = QPainterPath()
        circle.addEllipse(QPointF(cx, cy), r, r)
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setClipPath(outside.subtracted(circle))
        self.frame.host.look.fill(p, self)
        p.end()


class ContentFrame(QWidget):

    """Holds qutebrowser's tab widget (the page) inset by GAP, with rounded
    corners, as Zen shows the page."""

    def __init__(self, host):
        super().__init__(host)
        self.host = host
        self.widget = None
        self.rounded = True
        self.layout_ = QVBoxLayout(self)
        self.layout_.setContentsMargins(0, GAP, GAP, GAP)
        self.layout_.setSpacing(0)
        self.corners = [Corner(self, i) for i in range(4)]

    def set_widget(self, widget):
        if self.widget is widget and widget.parent() is self:
            return
        if self.widget is not None and self.widget is not widget:
            self.widget.removeEventFilter(self)
        self.widget = widget
        self.layout_.addWidget(widget)
        widget.installEventFilter(self)
        self._place_corners()

    def set_margins(self, left, top, right, bottom, rounded=True):
        self.layout_.setContentsMargins(left, top, right, bottom)
        self.rounded = rounded
        self._place_corners()

    def page_rect(self):
        """The page's place, in the frame's coordinates."""
        if self.widget is None:
            return QRect()
        return self.widget.geometry()

    def eventFilter(self, obj, event):
        if obj is self.widget and event.type() in (QEvent.Type.Resize,
                                                   QEvent.Type.Move,
                                                   QEvent.Type.Show):
            self._place_corners()
        return False

    def resizeEvent(self, event):
        super().resizeEvent(event)
        self._place_corners()

    def _place_corners(self):
        if self.widget is None:
            return
        geo = self.widget.geometry()
        r = PAGE_RADIUS
        spots = [geo.topLeft(), QPoint(geo.right() - r + 1, geo.top()),
                 QPoint(geo.right() - r + 1, geo.bottom() - r + 1),
                 QPoint(geo.left(), geo.bottom() - r + 1)]
        for corner, spot in zip(self.corners, spots):
            corner.setGeometry(QRect(spot, QSize(r, r)))
            corner.setVisible(self.rounded and geo.width() > 2 * r)
            corner.raise_()
            corner.update()
        self.host.update()

    @guarded
    def paintEvent(self, event):
        # The page's shadow (Zen: 0 3px 8px rgba(0, 0, 0, .24)).
        if not self.rounded or self.widget is None:
            return
        look = self.host.look
        page = QRectF(self.page_rect())
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setPen(Qt.PenStyle.NoPen)
        color = QColor(look.page_shadow)
        steps = 8
        for i in range(steps, 0, -1):
            color.setAlphaF(look.page_shadow.alphaF() * 0.32
                            * (1 - (i - 1) / steps) ** 2)
            p.setBrush(color)
            p.drawRoundedRect(page.adjusted(-i, -i + 3, i, i + 3),
                              PAGE_RADIUS + i, PAGE_RADIUS + i)
        p.end()


class EmptyPage(QWidget):

    """The space's empty page, over the whole of its tab (the manager's
    empty page): the window's colors through a pane of white, as Zen shows
    a space with no tab (--zen-transparent-browser-background: 10% on a
    dark space, 60% on a light one). The frame's corners round it."""

    def __init__(self, host, tab):
        super().__init__(tab)
        self.host = host
        tab.installEventFilter(self)
        self.setGeometry(tab.rect())
        self.show()

    def eventFilter(self, obj, event):
        if event.type() == QEvent.Type.Resize:
            self.setGeometry(obj.rect())
        return False

    @guarded
    def paintEvent(self, event):
        look = self.host.look
        pane = QColor(255, 255, 255)
        pane.setAlphaF(0.1 if look.dark else 0.6)
        p = QPainter(self)
        look.fill(p, self, event.rect())
        p.fillRect(event.rect(), pane)
        p.end()


class Host(QSplitter):

    """Holds the sidebar beside the page, in the window's layout, and paints
    the space's colors behind both."""

    def __init__(self, manager, options):
        super().__init__(Qt.Orientation.Horizontal)
        self.setObjectName("WorkspacesHost")
        self.setChildrenCollapsible(False)
        # The handle is the sidebar's padding on the page's side (Zen: the
        # page has no margin there), and it moves the sidebar's edge.
        self.setHandleWidth(PAD)
        self.setStyleSheet("QSplitter#WorkspacesHost::handle "
                           "{ background: transparent; }")
        self.manager = manager
        self.options = dict(options)
        self.look = Look(manager.store.active_space)
        self.status = StatusBarStyle(self)
        self.content = None
        self._fullscreen = False
        ui = manager.store.ui
        self._shown = bool(ui.get("sidebarVisible", self.options["show"]))
        self._width = int(ui.get("sidebarWidth", self.options["width"]))
        self.frame = ContentFrame(self)
        self.bar = Sidebar(manager, self)
        self.addWidget(self.bar)
        self.addWidget(self.frame)
        self.splitterMoved.connect(self._on_moved)
        manager.tb.cur_fullscreen_requested.connect(self._on_fullscreen)
        self._apply_visibility()

    def visible(self):
        """Whether the sidebar is to be shown (isVisible() is false until
        the window shows)."""
        return self._shown and not self._fullscreen

    def set_look(self, look):
        self.look = look
        self.update()
        self.frame.update()
        self.frame._place_corners()
        for pane in self.frame.findChildren(EmptyPage):
            pane.update()
        self.status.apply(look, self.visible())

    @guarded
    def paintEvent(self, event):
        p = QPainter(self)
        self.look.fill(p, self, event.rect())
        p.end()

    def set_content(self, widget):
        self.content = widget
        self.frame.set_widget(widget)
        self._arrange()

    def _left(self):
        return self.options["position"] != "right"

    def _arrange(self):
        left = self._left()
        self.insertWidget(0 if left else 1, self.bar)
        self.insertWidget(1 if left else 0, self.frame)
        self.setStretchFactor(self.indexOf(self.frame), 1)
        self.setStretchFactor(self.indexOf(self.bar), 0)
        self.bar.set_side(left)
        self._apply_margins()
        self._apply_sizes()

    def _apply_margins(self):
        if self._fullscreen:
            self.frame.set_margins(0, 0, 0, 0, rounded=False)
            return
        left = self._left()
        shown = self.visible()
        self.frame.set_margins(0 if shown and left else GAP, GAP,
                               0 if shown and not left else GAP, GAP)

    def _apply_sizes(self):
        if self.content is None:
            return
        total = max(self.width(), self._width + 200)
        sizes = [0, 0]
        sizes[self.indexOf(self.bar)] = self._width
        sizes[self.indexOf(self.frame)] = total - self._width - PAD
        self.setSizes(sizes)

    def apply_options(self, options):
        position = self.options.get("position")
        self.options.update(options)
        if options.get("position", position) != position:
            self._arrange()

    def _on_moved(self, *_):
        width = self.sizes()[self.indexOf(self.bar)]
        if width > 40:
            self._width = width
            self.manager.save_soon(slow=True)

    def resizeEvent(self, event):
        super().resizeEvent(event)
        if self.visible():
            self._apply_sizes()

    def _on_fullscreen(self, on):
        self._fullscreen = on
        self._apply_visibility()

    def _apply_visibility(self):
        self.bar.setVisible(self.visible())
        self._apply_margins()
        if self.visible():
            self._apply_sizes()
        self.status.apply(self.look, self.visible())

    def set_shown(self, shown):
        self._shown = shown
        self._apply_visibility()
        self.manager.save_soon(slow=True)

    def shown(self):
        return self._shown

    def ui_state(self):
        return {"sidebarVisible": self._shown, "sidebarWidth": self._width}


# --- gestures -------------------------------------------------------------------------

class Gestures(QObject):

    """The mouse and the touchpad over the sidebar, as Zen takes them
    (ZenSpacesSwipe.mjs, ZenSpaceManager.mjs):
      - a sideways two-finger swipe moves the space with the fingers and
        shows the one beside past a quarter of the width (scrolling right:
        the next one; it goes round past the last);
      - the tilt wheel, and Ctrl+wheel, show the space beside (200ms apart);
      - the mouse's back and forward buttons show the previous / next space.
    """

    def __init__(self, sidebar):
        super().__init__(sidebar)
        self.sidebar = sidebar
        self._mode = None       # a touchpad gesture: None, "vertical", "swipe", "ended"
        self._sum = 0.0         # its sideways pixels
        self._sum_y = 0.0
        self._tilt = 0.0        # a tilt wheel's notches, as pixels
        self._tilted = False
        self._last = 0.0
        self._last_wheel = 0.0
        self._seen = None       # the last wheel event looked at, and the answer
        self._seen_answer = False
        self._end = QTimer(self)
        self._end.setSingleShot(True)
        self._end.setInterval(160)
        self._end.timeout.connect(self._finish)

    def watch(self, widget):
        widget.installEventFilter(self)
        for child in widget.findChildren(QWidget):
            child.installEventFilter(self)

    def eventFilter(self, obj, event):
        kind = event.type()
        if kind == QEvent.Type.Wheel:
            # Not taken, an event goes on to the widgets around (each with
            # this filter): it is looked at once, the same answer after.
            pixel, angle = event.pixelDelta(), event.angleDelta()
            where = event.globalPosition()
            seen = (event.timestamp(), event.phase(), where.x(), where.y(),
                    pixel.x(), pixel.y(), angle.x(), angle.y())
            if seen != self._seen:
                self._seen = seen
                self._seen_answer = self._wheel(event)
            return self._seen_answer
        if kind == QEvent.Type.MouseButtonPress:
            button = event.button()
            if button in (Qt.MouseButton.BackButton,
                          Qt.MouseButton.ForwardButton):
                self.sidebar.switch_by(
                    -1 if button == Qt.MouseButton.BackButton else 1)
                return True
        return False

    def _wheel(self, event):
        """True when the event is taken (not passed on to scroll the tabs)."""
        phase = event.phase()
        if phase == Qt.ScrollPhase.NoScrollPhase:
            return self._notch(event)
        pixel = event.pixelDelta()
        now = time.monotonic()
        pause = now - self._last_wheel > 0.3
        self._last_wheel = now
        if phase == Qt.ScrollPhase.ScrollBegin or (
                pause and phase == Qt.ScrollPhase.ScrollUpdate):
            # A new gesture (some systems send no ScrollBegin): a swipe still
            # moving ends first.
            if self._mode == "swipe":
                self._finish()
            self._end.stop()
            self._mode, self._sum, self._sum_y = None, 0.0, 0.0
            if phase == Qt.ScrollPhase.ScrollBegin:
                return False
        if phase == Qt.ScrollPhase.ScrollUpdate:
            if self._mode is None:
                self._sum += pixel.x()
                self._sum_y += pixel.y()
                if abs(self._sum) + abs(self._sum_y) < 10:
                    return False
                # Clearly sideways (a slanted scroll down the tabs is not a
                # swipe).
                if abs(self._sum) > 2 * abs(self._sum_y) \
                        and self.sidebar.swipe_begin():
                    self._mode = "swipe"
                    self.sidebar.swipe_move(self._sum)
                    self._end.start()
                    return True
                self._mode = "vertical"
                return False
            if self._mode == "swipe":
                self._sum += pixel.x()
                self.sidebar.swipe_move(self._sum)
                self._end.start()
                return True
            return False
        if phase == Qt.ScrollPhase.ScrollEnd:
            if self._mode == "swipe":
                self._finish()
                return True
            self._mode, self._sum, self._sum_y = None, 0.0, 0.0
            return False
        # Momentum after a swipe belongs to it.
        return self._mode in ("swipe", "ended")

    def _notch(self, event):
        """A mouse wheel's notch: sideways (a tilt wheel) shows the space
        beside; up/down with Ctrl too (200ms apart, Zen's cooldown)."""
        pixel, angle = event.pixelDelta(), event.angleDelta()
        dx = pixel.x() if not pixel.isNull() else angle.x() / 120 * TILT
        dy = pixel.y() if not pixel.isNull() else angle.y() / 120 * TILT
        now = time.monotonic()
        if abs(dy) >= abs(dx):
            if event.modifiers() & Qt.KeyboardModifier.ControlModifier and dy:
                if now - self._last > 0.2:
                    self._last = now
                    self.sidebar.switch_by(-1 if dy > 0 else 1)
                return True
            return False
        if now - self._last > 0.35:
            self._tilt, self._tilted = 0.0, False
        self._last = now
        if not self._tilted:
            self._tilt += dx
            if abs(self._tilt) >= TILT:
                self._tilted = True
                self.sidebar.switch_by(1 if self._tilt < 0 else -1)
        return True

    def _finish(self):
        self._end.stop()
        if self._mode == "swipe":
            self._mode = "ended"
            self.sidebar.swipe_end(self._sum)
        self._sum = self._sum_y = 0.0


# --- the sidebar ----------------------------------------------------------------------

class Sidebar(QWidget):

    """The top bar, the Essentials, the space header, the tree and the
    spaces bar, over the window's background."""

    def __init__(self, manager, host):
        super().__init__()
        self.setObjectName("WorkspacesSidebar")
        self.setMinimumWidth(152)
        self.setMouseTracking(True)
        self.manager = manager
        self.host = host
        self.top = TopBar(self)
        self.body = QWidget(self)
        self.essentials = EssentialsGrid(self)
        self.header = SpaceHeader(self)
        self.header.clicked.connect(
            lambda: Menus(self).space(self.manager.store.active,
                                      at=self.header))
        self.tree = TabTree(self)
        self.spaces = SpaceBar(self)
        body = QVBoxLayout(self.body)
        body.setContentsMargins(0, 0, 0, 0)
        body.setSpacing(0)
        body.addWidget(self.essentials)
        body.addWidget(self.header)
        body.addWidget(self.tree, 1)
        self.layout_ = QVBoxLayout(self)
        self.layout_.setSpacing(0)
        self.layout_.addWidget(self.top)
        self.layout_.addWidget(self.body, 1)
        self.layout_.addWidget(self.spaces)
        self.set_side(host.options.get("position") != "right")
        self.setStyleSheet(host.look.tooltip_css())
        self.gestures = Gestures(self)
        self._shown_space = None
        self._slide = None          # the Slide running (a picture moving)
        self._swipe = None          # (cover, picture) while a swipe moves
        self._swipe_switched = False
        self._hover = False
        # Built again on the next turn of the event loop, not inside the
        # click or drop that changed things (Qt is still using the old rows).
        self._rebuild_timer = QTimer(self)
        self._rebuild_timer.setSingleShot(True)
        self._rebuild_timer.setInterval(0)
        self._rebuild_timer.timeout.connect(self.rebuild)
        manager.changed.connect(self._rebuild_timer.start)
        manager.tab_changed.connect(self.update_tab)
        manager.current_changed.connect(self.update_current)
        self.rebuild()

    def set_side(self, left):
        # Zen: 5px padding, none at the top (the buttons' row has its own),
        # none on the page's side (the splitter's handle is that gap).
        self.layout_.setContentsMargins(PAD if left else 0, 0,
                                        0 if left else PAD, PAD)

    @property
    def look(self):
        return self.host.look

    def hovered(self):
        """Whether the mouse is over the sidebar (Zen shows more then)."""
        return self._hover

    def enterEvent(self, event):
        self._set_hover(True)
        super().enterEvent(event)

    def leaveEvent(self, event):
        self._set_hover(False)
        super().leaveEvent(event)

    def _set_hover(self, on):
        if on != self._hover:
            self._hover = on
            self.top.url.update()
            self.tree.viewport().update()

    def rebuild(self):
        store = self.manager.store
        space = store.active_space
        look = Look(space)
        if look.signature != self.host.look.signature:
            self.host.set_look(look)
            self.setStyleSheet(look.tooltip_css())
        old = self._shown_space
        if old is not None and old != space.uuid and self.isVisible() \
                and old in [s.uuid for s in store.spaces] \
                and not self._swipe_switched:
            self._start_slide(self._direction(old, space.uuid))
        self._swipe_switched = False
        self._shown_space = space.uuid
        self.header.show_space(store, space)
        self.header.setToolTip(self._space_tip(space))
        self.essentials.rebuild()
        self.tree.rebuild()
        self.spaces.rebuild()
        self.top.refresh()
        self.gestures.watch(self)
        self.update()

    def _direction(self, old, new):
        """1 when new is the next space (going round past the last), -1 when
        the previous one, else by their places."""
        store = self.manager.store
        count = len(store.spaces)
        a, b = store.space_index(old), store.space_index(new)
        if (a + 1) % count == b:
            return 1
        if (a - 1) % count == b:
            return -1
        return 1 if b > a else -1

    def _picture(self):
        """The body (Essentials, the space's name, the tabs) as a picture over
        the background."""
        area = self.body
        ratio = _ratio(area)
        pix = QPixmap(max(1, int(area.width() * ratio)),
                      max(1, int(area.height() * ratio)))
        pix.setDevicePixelRatio(ratio)
        pix.fill(Qt.GlobalColor.transparent)
        p = QPainter(pix)
        self.look.fill(p, area)
        p.end()
        area.render(pix, QPoint(0, 0), flags=QWidget.RenderFlag.DrawChildren)
        label = QLabel(self)
        label.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)
        label.setPixmap(pix)
        label.setGeometry(area.geometry())
        return label

    def _stop_slide(self):
        """Stop the slide running, if one is: its picture goes at once."""
        slide, self._slide = self._slide, None
        if slide is not None:
            slide.stop()

    def _slide_done(self, slide):
        if self._slide is slide:
            self._slide = None

    def _animate(self, label, end):
        """Move a picture to end (Zen's 250ms, no bounce), then take it away."""
        self._stop_slide()
        self._slide = Slide(self, label, end, done=self._slide_done)

    def _start_slide(self, direction, picture=None):
        """The old space's picture slides out sideways over the new one."""
        area = self.body
        if area.width() < 10 or area.height() < 10:
            self._stop_slide()
            if picture is not None:
                picture.hide()
                picture.deleteLater()
            return
        cover = picture or self._picture()
        cover.show()
        cover.raise_()
        self._animate(cover, QPoint(area.x() - direction * area.width(), area.y()))

    # --- a swipe that follows the fingers ---------------------------------------

    def _drop_swipe(self):
        """Take a swipe's pictures away (it ended, or another one began)."""
        swipe, self._swipe = self._swipe, None
        for widget in swipe or ():
            widget.hide()
            widget.deleteLater()

    def swipe_begin(self):
        if len(self.manager.store.spaces) < 2 or self.body.width() < 10 \
                or not self.isVisible():
            return False
        self.flush()
        self._stop_slide()
        self._drop_swipe()
        cover = BackgroundCover(self)
        cover.setGeometry(self.body.geometry())
        cover.show()
        picture = self._picture()
        picture.show()
        picture.raise_()
        self._swipe = (cover, picture)
        return True

    def swipe_move(self, total):
        if self._swipe is None:
            return
        width = self.body.width()
        # Zen's rubber band: it follows by half, stiffer the farther it goes.
        factor = min(1.0, 1 - abs(total) / (width * 4.5))
        offset = total / 2 * max(0.5, factor)
        self._swipe[1].move(self.body.x() + int(offset), self.body.y())

    def swipe_end(self, total):
        if self._swipe is None:
            return
        cover, picture = self._swipe
        self._swipe = None
        cover.hide()
        cover.deleteLater()
        width = max(1, self.body.width())
        if abs(total) >= width * SWIPE_COMMIT:
            step = 1 if total < 0 else -1
            self._swipe_switched = True
            try:
                self.manager.switch_by(step)
            except ModelError as e:
                qb.error(str(e))
            self.flush()
            self._swipe_switched = False
            self._start_slide(step, picture)
            self.done()
            return
        # Not far enough: it springs back.
        self._animate(picture, self.body.pos())

    def hideEvent(self, event):
        # Hidden (Alt+A, fullscreen) in the middle of a slide or a swipe.
        self._stop_slide()
        self._drop_swipe()
        super().hideEvent(event)

    def _space_tip(self, space):
        what = space_container_tip(self.manager.store, space)
        colors = theme.describe(space.theme)
        tip = f"{space.name} — {what}" if what else space.name
        return f"{tip}\nColors: {colors}"

    def flush(self):
        """Build it now when a rebuild is due (not from inside a click)."""
        if self._rebuild_timer.isActive():
            self._rebuild_timer.stop()
            self.rebuild()

    def update_tab(self, tab_id):
        if not self._rebuild_timer.isActive():
            self.tree.update_tab(tab_id)
            self.essentials.update_tab(tab_id)
            if tab_id == self.manager.current_id():
                self.top.refresh()

    def update_current(self):
        if not self._rebuild_timer.isActive():
            self.tree.update_current()
            self.essentials.update_current()
        self.top.refresh()

    def done(self):
        """After a click: the keyboard goes back to the page."""
        qb.focus(self.manager.tb)

    def act(self, fn, *args, **kwargs):
        """Run a manager action, showing a ModelError as a message."""
        self.manager.flush()
        try:
            fn(*args, **kwargs)
        except ModelError as e:
            qb.error(str(e))
        self.done()

    def switch_by(self, step):
        if len(self.manager.store.spaces) > 1:
            self.act(self.manager.switch_by, step)

    def current_tab(self):
        """The qutebrowser tab shown, when it has a page (not a sleeping one)."""
        man = self.manager
        tab_id = man.current_id()
        if tab_id is None or man.state(tab_id) != "loaded":
            return None
        return man.objs.get(tab_id)

    def history(self, back):
        tab = self.current_tab()
        if tab is None:
            return
        try:
            if back and tab.history.can_go_back():
                tab.history.back()
            elif not back and tab.history.can_go_forward():
                tab.history.forward()
        except Exception as e:  # noqa: BLE001 - qutebrowser's own message
            qb.error(str(e))
        self.done()

    def reload_or_stop(self):
        tab = self.current_tab()
        if tab is None:
            return
        if self.manager.loading(self.manager.current_id()):
            tab.stop()
        else:
            tab.reload()
        self.done()

    def command(self, text):
        qb.run_command(self.manager.win, text)


class Slide(QObject):

    """A picture moved to a place over SWITCH_MS (easing out, as Zen's
    no-bounce spring), then deleted. Driven by a timer and a clock, not by
    Qt's animations: their clock can wait for frames the page never draws,
    and a picture would stay on the sidebar."""

    def __init__(self, parent, label, end, done=None):
        super().__init__(parent)
        self.label = label
        self.start = QPoint(label.pos())
        self.end = QPoint(end)
        self._done = done
        self._clock = QElapsedTimer()
        self._clock.start()
        self._timer = QTimer(self)
        self._timer.setInterval(15)
        self._timer.timeout.connect(self._tick)
        self._timer.start()
        self._tick()

    def _tick(self):
        t = min(1.0, self._clock.elapsed() / SWITCH_MS)
        eased = 1 - (1 - t) ** 3
        self.label.move(
            int(round(self.start.x() + (self.end.x() - self.start.x()) * eased)),
            int(round(self.start.y() + (self.end.y() - self.start.y()) * eased)))
        if t >= 1.0:
            self.stop()

    def stop(self):
        """End now: the picture goes."""
        if self._timer is None:
            return
        self._timer.stop()
        self._timer = None
        self.label.hide()
        self.label.deleteLater()
        if self._done is not None:
            self._done(self)
        self.deleteLater()


class BackgroundCover(QWidget):

    """The background alone, over the body while a swipe moves its picture."""

    def __init__(self, sidebar):
        super().__init__(sidebar)
        self.sidebar = sidebar
        self.setAttribute(Qt.WidgetAttribute.WA_TransparentForMouseEvents)

    @guarded
    def paintEvent(self, event):
        p = QPainter(self)
        self.sidebar.look.fill(p, self)
        p.end()


# --- the top: buttons and the address ---------------------------------------------------

class FlatButton(QToolButton):

    """An icon button as Zen's toolbar buttons: 28px, 8px squircle, the hover
    background, the icon at 70% opacity of the text."""

    def __init__(self, parent, sidebar, name, tip, size=BUTTON):
        super().__init__(parent)
        self.sidebar = sidebar
        self.name = name
        self._hover = False
        self.setToolTip(tip)
        self.setFixedSize(size, size)
        self.setFocusPolicy(Qt.FocusPolicy.NoFocus)

    def set_icon_name(self, name):
        if name != self.name:
            self.name = name
            self.update()

    def enterEvent(self, event):
        self._hover = True
        self.update()
        super().enterEvent(event)

    def leaveEvent(self, event):
        self._hover = False
        self.update()
        super().leaveEvent(event)

    @guarded
    def paintEvent(self, event):
        look = self.sidebar.look
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        if self.isEnabled() and (self._hover or self.isDown()):
            p.fillPath(_rounded(self.rect(), BUTTON_RADIUS),
                       look.pressed if self.isDown() else look.hover)
        color = QColor(look.text_solid)
        color.setAlphaF(0.7 if self.isEnabled() else 0.25)
        size = 16
        pix = icons.pixmap(self.name, _hex(color), size, _ratio(self))
        p.drawPixmap(QPointF((self.width() - size) / 2,
                             (self.height() - size) / 2), pix)
        p.end()


class UrlBar(QWidget):

    """The page's address as Zen's field in the sidebar: the site alone (no
    https:// nor www., other schemes kept); over the sidebar, a button that
    copies the address shows at its end. A click edits the address on
    qutebrowser's command line; a right click has more."""

    def __init__(self, top):
        super().__init__(top)
        self.top = top
        self.sidebar = top.sidebar
        self._hover = False
        self.url = ""
        self.title = ""
        self.setFixedHeight(FIELD_ROW)
        self.setMouseTracking(True)
        self.setCursor(Qt.CursorShape.ArrowCursor)
        self.setSizePolicy(QSizePolicy.Policy.Expanding,
                           QSizePolicy.Policy.Fixed)

    def set_page(self, url, title):
        if (url, title) != (self.url, self.title):
            self.url, self.title = url, title
            self.setToolTip(f"{title}\n{url}" if title and title != url else url)
            self.update()

    def shown_text(self):
        """Zen's address in the sidebar (ZenUrlbarController.mjs)."""
        url = qb.QUrl(self.url)
        if not self.url:
            return "Search or type a URL"
        host = url.host()
        if url.port() != -1:
            host += f":{url.port()}"
        if url.scheme() == "https" and host:
            return host[4:] if host.startswith("www.") else host
        if url.scheme() in ("http", "ftp") and host:
            return f"{url.scheme()}://{host}"
        return url.toDisplayString()

    def _pill(self):
        top = (self.height() - FIELD_H) // 2
        return QRect(0, top, self.width(), FIELD_H)

    def _copy_rect(self):
        pill = self._pill()
        return QRect(pill.right() - 28, pill.top() + 3, 26, FIELD_H - 6)

    def enterEvent(self, event):
        self._hover = True
        self.update()
        super().enterEvent(event)

    def leaveEvent(self, event):
        self._hover = False
        self.update()
        super().leaveEvent(event)

    def mouseMoveEvent(self, event):
        self.update()
        super().mouseMoveEvent(event)

    @guarded
    def paintEvent(self, event):
        look = self.sidebar.look
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        pill = self._pill()
        path = _rounded(pill, RADIUS)
        p.fillPath(path, look.field_hover if self._hover else look.field)
        show_copy = self.sidebar.hovered() and bool(self.url)
        right = pill.right() - (32 if show_copy else 8)
        if show_copy:
            spot = self._copy_rect()
            mouse = self.mapFromGlobal(QCursor.pos())
            if spot.contains(mouse):
                p.fillPath(_rounded(spot, BUTTON_RADIUS), look.hover)
            color = QColor(look.text_solid)
            color.setAlphaF(0.7)
            pix = icons.pixmap("copy", _hex(color), 14, _ratio(self))
            p.drawPixmap(QPointF(spot.x() + 6, spot.y() + (spot.height() - 14) / 2),
                         pix)
        font = _font(QFont.Weight.Medium)
        p.setFont(font)
        p.setPen(look.text if self.url else look.dim)
        text_rect = QRect(pill.left() + 10, pill.top(),
                          max(0, right - pill.left() - 10), pill.height())
        p.drawText(text_rect, Qt.AlignmentFlag.AlignVCenter
                   | Qt.AlignmentFlag.AlignLeft,
                   QFontMetrics(font).elidedText(self.shown_text(),
                                                 Qt.TextElideMode.ElideRight,
                                                 text_rect.width()))
        p.end()

    def mouseReleaseEvent(self, event):
        pos = event.position().toPoint()
        if event.button() == Qt.MouseButton.LeftButton and self.rect().contains(pos):
            if self.sidebar.hovered() and self.url \
                    and self._copy_rect().contains(pos):
                self.sidebar.command("yank")
            else:
                self.edit()
        elif event.button() == Qt.MouseButton.MiddleButton:
            self.sidebar.command("open -t -- {clipboard}")
        super().mouseReleaseEvent(event)

    def edit(self):
        self.sidebar.command("cmd-set-text :open {url:pretty}" if self.url
                             else "cmd-set-text -s :open")

    def contextMenuEvent(self, event):
        side = self.sidebar
        menu = ZenMenu(side.look, parent=side)
        menu.addAction("Edit the address", self.edit)
        menu.addAction("Copy the address", lambda *_: side.command("yank"))
        menu.addAction("Copy the title", lambda *_: side.command("yank title"))
        menu.addAction("Copy as a Markdown link",
                       lambda *_: side.command("yank markdown"))
        menu.addSeparator()
        menu.addAction("Duplicate the tab", lambda *_: side.command("tab-clone"))
        menu.addAction("Open the clipboard's address",
                       lambda *_: side.command("open -t -- {clipboard}"))
        menu.exec(event.globalPos())


class TopBar(QWidget):

    """Zen's top row in the sidebar (the menu, hiding the sidebar; back,
    forward and reload, stop while loading) over the address."""

    def __init__(self, sidebar):
        super().__init__(sidebar)
        self.sidebar = sidebar
        self._tab = None
        self.menu = FlatButton(self, sidebar, "menu", "Menu")
        self.hide_bar = FlatButton(self, sidebar, "sidebar",
                                   "Hide the sidebar (Alt+A shows it again)")
        self.back = FlatButton(self, sidebar, "back", "Back")
        self.forward = FlatButton(self, sidebar, "forward", "Forward")
        self.reload = FlatButton(self, sidebar, "reload", "Reload")
        self.menu.clicked.connect(self._show_menu)
        self.hide_bar.clicked.connect(
            lambda: sidebar.act(sidebar.host.set_shown, False))
        self.back.clicked.connect(lambda: sidebar.history(back=True))
        self.forward.clicked.connect(lambda: sidebar.history(back=False))
        self.reload.clicked.connect(sidebar.reload_or_stop)
        self.url = UrlBar(self)
        row = QHBoxLayout()
        row.setContentsMargins(0, 4, 0, 4)
        row.setSpacing(0)
        for button in (self.menu, self.hide_bar):
            row.addWidget(button)
        row.addStretch(1)
        for button in (self.back, self.forward, self.reload):
            row.addWidget(button)
        layout = QVBoxLayout(self)
        layout.setContentsMargins(0, 0, 0, 0)
        layout.setSpacing(0)
        layout.addLayout(row)
        layout.addWidget(self.url)

    def _show_menu(self):
        side = self.sidebar
        man = side.manager
        menu = ZenMenu(side.look, parent=side)
        menu.addAction("New tab", lambda *_: side.command("cmd-set-text -s :open -t"))
        menu.addAction("New space…", lambda *_: Menus(side).ask_new_space())
        menu.addAction("New folder…", lambda *_: Menus(side)._ask(
            "New folder name:", "", man.new_folder))
        menu.addSeparator()
        menu.addAction("History", lambda *_: side.command("open -t qute://history"))
        menu.addAction("Bookmarks", lambda *_: side.command(
            "open -t qute://bookmarks"))
        menu.addAction("Settings", lambda *_: side.command("open -t qute://settings"))
        sync = man.sync
        if sync is not None:
            menu.addSeparator()
            status = menu.addAction(sync.describe())
            status.setEnabled(False)
            if not sync.signed_in:
                menu.addAction("Sign in to sync with Zen…",
                               lambda *_: side.command("ws-sync-login"))
            elif not sync.state.joined:
                menu.addAction("Send these tabs to the account…",
                               lambda *_: sync.offer_join())
            else:
                menu.addAction("Sync with Zen now",
                               lambda *_: side.command("ws-sync"))
            if sync.signed_in:
                menu.addAction("Sign out of Zen sync",
                               lambda *_: side.command("ws-sync-logout"))
        menu.addSeparator()
        menu.addAction("Hide the sidebar",
                       lambda *_: side.act(side.host.set_shown, False))
        menu.exec(self.menu.mapToGlobal(self.menu.rect().bottomLeft()))

    def _follow(self, tab):
        """Listen to the shown tab's loading."""
        if tab is self._tab:
            return
        if self._tab is not None:
            try:
                self._tab.load_progress.disconnect(self._on_progress)
            except (TypeError, RuntimeError):
                pass
        self._tab = tab
        if tab is not None:
            tab.load_progress.connect(self._on_progress)

    def _on_progress(self, _value):
        self.refresh()

    def refresh(self):
        side = self.sidebar
        man = side.manager
        tab_id = man.current_id()
        tab = side.current_tab()
        self._follow(tab)
        loading = bool(tab_id and man.loading(tab_id))
        try:
            back = bool(tab and tab.history.can_go_back())
            forward = bool(tab and tab.history.can_go_forward())
        except Exception:  # noqa: BLE001 - a tab on its way out
            back = forward = False
        self.back.setEnabled(back)
        self.forward.setEnabled(forward)
        self.reload.set_icon_name("stop" if loading else "reload")
        self.reload.setToolTip("Stop loading" if loading else "Reload")
        url = man.url(tab_id) if tab_id else ""
        title = man.title(tab_id) if tab_id else ""
        self.url.set_page(url or "", title or "")


# --- the space shown --------------------------------------------------------------------

class SpaceHeader(QWidget):

    """The space shown, as Zen's workspace indicator: its icon, its name, its
    container as a dot (a colored one: the container its new tabs open in; a
    white one: a new temporary container for each). Over it: the pill, the
    menu button, and (with pinned tabs) the chevron that shows or hides them.
    A click opens the space's menu."""

    clicked = pyqtSignal()

    def __init__(self, sidebar):
        super().__init__(sidebar)
        self.setObjectName("WorkspacesSpaceHeader")
        self.sidebar = sidebar
        self.space = None
        self.dot = None   # what the dot shows: a color, "temporary" or None
        self._dot_color = None
        self._hover = False
        self.setFixedHeight(HEADER)
        self.setMouseTracking(True)
        self.setSizePolicy(QSizePolicy.Policy.Expanding,
                           QSizePolicy.Policy.Fixed)

    def show_space(self, store, space):
        self.space = space
        if space.container and not space.temporary:
            self.dot = container_color(store, space.container)
            self._dot_color = self.dot
        else:
            self.dot = "temporary"
            self._dot_color = model.COLOR_HEX[model.TEMPORARY_COLOR]
        self.update()

    def text(self):
        """The space's name and icon as text (for tests and tools)."""
        if self.space is None:
            return ""
        return f"{show_icon(self.space.icon)} {self.space.name}".strip()

    def _icon_rect(self):
        return QRect(14, 0, 22, self.height())

    def _has_pins(self):
        return bool(self.space is not None and self.space.pinned)

    def enterEvent(self, event):
        self._hover = True
        self.update()
        super().enterEvent(event)

    def leaveEvent(self, event):
        self._hover = False
        self.update()
        super().leaveEvent(event)

    def mouseMoveEvent(self, event):
        self.update()
        super().mouseMoveEvent(event)

    @guarded
    def paintEvent(self, event):
        if self.space is None:
            return
        look = self.sidebar.look
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        rect = self.rect()
        ratio = _ratio(self)
        if self._hover:
            pill = QRectF(2, 4, rect.width() - 4, rect.height() - 8)
            p.fillPath(_rounded(pill, RADIUS), look.hover)
        icon_rect = self._icon_rect()
        mouse = self.mapFromGlobal(QCursor.pos())
        has_icon = bool(show_icon(self.space.icon)
                        or icons.zen_icon_name(self.space.icon))
        chevron = self._hover and self._has_pins() and icon_rect.contains(mouse)
        if chevron:
            name = "chevron-right" if self.space.collapsed_pins else "chevron-down"
            pix = icons.pixmap(name, _hex(look.text), 16, ratio)
            p.drawPixmap(QPointF(icon_rect.x() + 3, (rect.height() - 16) / 2), pix)
        elif has_icon:
            draw_space_icon(p, icon_rect, self.space, look.icon, 16, ratio)
        font = _font(QFont.Weight.DemiBold)
        p.setFont(font)
        metrics = QFontMetrics(font)
        # Zen: without an icon the name takes the icon's place.
        x = icon_rect.right() + 8 if has_icon or chevron else icon_rect.x() + 2
        right = rect.width() - (36 if self._hover else 10)
        name = metrics.elidedText(self.space.name, Qt.TextElideMode.ElideRight,
                                  max(10, right - x - 18))
        p.setPen(look.dim)
        p.drawText(QRect(x, 0, right - x, rect.height()),
                   Qt.AlignmentFlag.AlignVCenter | Qt.AlignmentFlag.AlignLeft,
                   name)
        if self._dot_color:
            dot_x = x + metrics.horizontalAdvance(name) + 9
            if dot_x + 8 < right:
                p.setPen(Qt.PenStyle.NoPen)
                p.setBrush(QColor(self._dot_color))
                p.drawEllipse(QPointF(dot_x + 4, rect.height() / 2), 4, 4)
        if self._hover:
            spot = QRect(rect.width() - 33, (rect.height() - 26) // 2, 26, 26)
            if spot.contains(mouse):
                p.fillPath(_rounded(spot, 8), look.hover)
            pix = icons.pixmap("menu", _hex(look.dim), 16, ratio)
            p.drawPixmap(QPointF(spot.x() + 5, spot.y() + 5), pix)
        p.end()

    def mouseReleaseEvent(self, event):
        pos = event.position().toPoint()
        if event.button() == Qt.MouseButton.LeftButton and self.rect().contains(pos):
            if self._has_pins() and self._icon_rect().contains(pos):
                self.sidebar.act(self.sidebar.manager.toggle_pins)
            else:
                self.clicked.emit()
        super().mouseReleaseEvent(event)

    def contextMenuEvent(self, event):
        self.clicked.emit()


# --- the tree's rows -------------------------------------------------------------------

class RowDelegate(QStyledItemDelegate):

    """Draws the rows as Zen does: 36px backgrounds 2px inside 40px rows,
    rounded, the selected one raised, the container's color along the left
    edge (not the space's own), the × (the - of a pinned tab) on hover, the
    line with its Clear button, and the keyboard's marked row (the cursor)."""

    def __init__(self, view):
        super().__init__(view)
        self.view = view

    def sizeHint(self, option, index):
        if index.data(KIND_ROLE) == "separator":
            return QSize(option.rect.width(), SEPARATOR)
        return QSize(option.rect.width(), ROW)

    @guarded
    def paint(self, painter, option, index):
        view = self.view
        look = view.sidebar.look
        kind = index.data(KIND_ROLE)
        store = view.manager.store
        if (kind == "tab" and index.data(ID_ROLE) not in store.tabs) or \
                (kind == "folder" and index.data(ID_ROLE) not in store.folders):
            return    # gone already; the rows are built again in a moment
        painter.save()
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        if kind == "separator":
            self._separator(painter, option.rect, look)
            painter.restore()
            return
        row = option.rect.adjusted(INSET, INSET, -INSET, -INSET)
        path = _rounded(row, RADIUS)
        current = bool(index.data(CURRENT_ROLE))
        hover = bool(option.state & QStyle.StateFlag.State_MouseOver)
        if current:
            painter.fillPath(_rounded(QRectF(row).adjusted(0, 0.8, 0, 0.8),
                                      RADIUS), look.shadow)
            painter.fillPath(path, look.selected)
        elif hover:
            painter.fillPath(path, look.hover)
        color = index.data(CONTAINER_ROLE)
        if color and kind == "tab":
            painter.save()
            painter.setClipPath(path)
            painter.fillRect(QRect(row.left(), row.top(), 3, row.height()),
                             QColor(color))
            painter.restore()
        tab_id = index.data(ID_ROLE)
        ratio = _ratio(view)
        asleep = kind == "tab" and view.asleep(index)
        if asleep:
            painter.setOpacity(0.5)       # Zen: a discarded tab at .5
        text_color = look.text
        label_x = row.left() + 35
        if kind == "tab":
            icon_rect = QRect(row.left() + 9, row.top() + (row.height() - ICON) // 2,
                              ICON, ICON)
            covered = False
            if view.manager.changed_from_pin(tab_id):
                covered = self._pin_cap(painter, row, index, look, ratio)
                label_x += 8
            if covered:
                pass
            elif view.manager.loading(tab_id):
                self._spinner(painter, icon_rect, look)
            else:
                icon = index.data(Qt.ItemDataRole.DecorationRole)
                if icon is not None and not icon.isNull():
                    icon.paint(painter, icon_rect)
                else:
                    painter.fillPath(_rounded(icon_rect, 4), look.field)
        elif kind == "folder":
            folder = view.manager.store.folders.get(tab_id)
            opened = folder is not None and not folder.collapsed
            dots = folder is not None and folder.collapsed and \
                view.manager.current_id() in view.manager.store.folder_tabs(tab_id)
            zen_folder.draw(painter, QRect(row.left() + 5,
                                           row.top() + (row.height() - 28) // 2,
                                           28, 28),
                            look.folder, opened, dots,
                            show_icon(folder.icon) if folder else "",
                            _font(pixel=9))
            label_x = row.left() + 37
        elif kind == "newtab":
            color = QColor(look.text_solid)
            color.setAlphaF(0.7)
            pix = icons.pixmap("plus", _hex(color), ICON, ratio)
            painter.drawPixmap(QPointF(row.left() + 11,
                                       row.top() + (row.height() - ICON) / 2), pix)
            text_color = look.dim
        right = row.right() - 6
        if kind == "tab":
            for name in reversed(view.row_buttons(index, hover)):
                spot = QRect(right - 24, row.top() + (row.height() - 24) // 2,
                             24, 24)
                if view.button_hovered(index, name):
                    painter.fillPath(_rounded(spot, BUTTON_RADIUS),
                                     look.pressed if view.pressed_button(index) == name
                                     else look.hover)
                pix = icons.pixmap(name, _hex(look.text), 16, ratio)
                painter.drawPixmap(QPointF(spot.x() + 4, spot.y() + 4), pix)
                right -= 26
            mark = index.data(ROUTE_ROLE)
            if mark:
                draw_route_mark(painter, QRect(right - 18, row.top() + (row.height() - ICON) // 2,
                                               ICON, ICON), mark, look, ratio)
                right -= 22
        font = view.font()
        if kind == "folder":
            font = QFont(font)
            font.setWeight(QFont.Weight.DemiBold)
        painter.setFont(font)
        painter.setPen(text_color)
        label = QRect(label_x, row.top(), max(0, right - label_x), row.height())
        text = index.data(Qt.ItemDataRole.DisplayRole) or ""
        painter.drawText(label, Qt.AlignmentFlag.AlignVCenter
                         | Qt.AlignmentFlag.AlignLeft,
                         QFontMetrics(font).elidedText(
                             text, Qt.TextElideMode.ElideRight, label.width()))
        painter.setOpacity(1.0)
        if index.data(CURSOR_ROLE):
            painter.setPen(QPen(look.accent, 1.5))
            painter.setBrush(Qt.BrushStyle.NoBrush)
            painter.drawPath(_rounded(QRectF(row).adjusted(0.75, 0.75, -0.75, -0.75),
                                      RADIUS))
        painter.restore()

    def _separator(self, painter, rect, look):
        """Zen's line under the pinned tabs; over the sidebar its Clear
        button takes the line's end (at half strength; full over it)."""
        y = rect.center().y() + 0.5
        left = rect.left() + INSET + 4
        right = rect.right() - INSET
        if self.view.sidebar.hovered():
            spot = self.view.clear_rect(rect)
            strong = spot.contains(self.view.viewport().mapFromGlobal(
                QCursor.pos()))
            color = QColor(look.text_solid)
            color.setAlphaF(0.9 if strong else 0.45)
            painter.setFont(_font(QFont.Weight.Medium, pixel=10))
            metrics = painter.fontMetrics()
            width = metrics.horizontalAdvance("Clear") + 14
            x = spot.right() - width
            pix = icons.pixmap("dart-down", _hex(color), 10, _ratio(self.view))
            painter.drawPixmap(QPointF(x, rect.center().y() - 4.5), pix)
            painter.setPen(color)
            painter.drawText(QRect(x + 12, rect.top(), width, rect.height()),
                             Qt.AlignmentFlag.AlignVCenter
                             | Qt.AlignmentFlag.AlignLeft, "Clear")
            right = x - 6
        painter.setPen(QPen(look.line, 1))
        painter.drawLine(QPointF(left, y), QPointF(right, y))

    def _pin_cap(self, painter, row, index, look, ratio):
        """A pinned tab on another page, as Zen's: a slash after its icon; over
        the icon (the cap) the way back to the pinned page. True when the cap
        covers the icon."""
        cap = QRect(row.left(), row.top(), CAP, row.height())
        if self.view.button_hovered(index, "reset"):
            painter.save()
            clip = QPainterPath()
            clip.addRect(QRectF(cap))
            painter.setClipPath(clip.intersected(_rounded(row, RADIUS)))
            painter.fillRect(cap, look.hover)
            painter.restore()
            pix = icons.pixmap("reset", _hex(look.text), ICON, ratio)
            painter.drawPixmap(QPointF(cap.x() + 9,
                                       cap.y() + (cap.height() - ICON) / 2), pix)
            return True
        painter.save()
        painter.translate(cap.right() + 1, cap.center().y() + 0.5)
        painter.rotate(15)
        painter.fillPath(_rounded(QRectF(-1.25, -8, 2.5, 16), 1.5),
                         _rgba((255, 255, 255) if look.dark else (0, 0, 0), 0.3))
        painter.restore()
        return False

    @staticmethod
    def _spinner(painter, rect, look):
        angle = int((time.monotonic() * 360 * 1.2) % 360)
        pen = QPen(look.text, 1.8)
        pen.setCapStyle(Qt.PenCapStyle.RoundCap)
        painter.setPen(pen)
        painter.drawArc(QRectF(rect).adjusted(1.5, 1.5, -1.5, -1.5),
                        -angle * 16, 260 * 16)


class TabTree(QTreeWidget):

    """The pinned folders and tabs, the line, and the normal tabs."""

    def __init__(self, sidebar):
        super().__init__(sidebar)
        self.sidebar = sidebar
        self.manager = sidebar.manager
        self.items = {}
        self._building = False
        self._pressed = None    # (tab id, button name) pressed on a row
        self._mouse = None      # the mouse in the viewport
        # The keyboard's marked row: a tab's or folder's id, "newtab", or
        # None; and the selected tab when it was moved last.
        self.cursor = None
        self._cursor_from = None
        self.setHeaderHidden(True)
        self.setRootIsDecorated(False)
        self.setItemsExpandable(False)
        self.setExpandsOnDoubleClick(False)
        self.setIndentation(INDENT)
        self.setUniformRowHeights(False)
        self.setIconSize(QSize(ICON, ICON))
        self.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.setSelectionMode(QAbstractItemView.SelectionMode.NoSelection)
        self.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.setVerticalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.setVerticalScrollMode(QAbstractItemView.ScrollMode.ScrollPerPixel)
        self.setFrameShape(QTreeWidget.Shape.NoFrame)
        self.setTextElideMode(Qt.TextElideMode.ElideRight)
        self.setMouseTracking(True)
        self.viewport().setMouseTracking(True)
        self.viewport().setAttribute(Qt.WidgetAttribute.WA_Hover, True)
        self.viewport().setAutoFillBackground(False)
        self.setAutoFillBackground(False)
        self.setStyleSheet("QTreeWidget { background: transparent; border: none; }"
                           "QTreeWidget::branch { image: none; border-image: none;"
                           " background: transparent; }")
        font = qb.tab_font()
        if font is not None:
            self.setFont(font)
        self.setDragEnabled(True)
        self.setAcceptDrops(True)
        self.setDropIndicatorShown(True)
        self.setDragDropMode(QAbstractItemView.DragDropMode.DragDrop)
        self.setDefaultDropAction(Qt.DropAction.MoveAction)
        self.setItemDelegate(RowDelegate(self))
        self.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.customContextMenuRequested.connect(self._menu)
        self.itemClicked.connect(self._clicked)
        self._spin = QTimer(self)
        self._spin.setInterval(80)
        self._spin.timeout.connect(self._spin_tick)

    # --- building --------------------------------------------------------------

    def rebuild(self):
        store = self.manager.store
        space = store.active_space
        scroll = self.verticalScrollBar().value()
        self._building = True
        self.setUpdatesEnabled(False)
        try:
            self.clear()
            self.items = {}
            self._add_items(None, space.pinned, store)
            if space.collapsed_pins:
                self._hide_pins()
            line = QTreeWidgetItem(self)
            line.setData(0, KIND_ROLE, "separator")
            line.setFlags(Qt.ItemFlag.ItemIsEnabled
                          | Qt.ItemFlag.ItemIsDropEnabled)
            line.setToolTip(0, "Normal tabs below; Clear (or a right click) "
                               "closes them")
            new = QTreeWidgetItem(self)
            new.setData(0, KIND_ROLE, "newtab")
            new.setText(0, "New Tab")
            new.setFlags(Qt.ItemFlag.ItemIsEnabled
                         | Qt.ItemFlag.ItemIsDropEnabled)
            for tab_id in space.normal:
                self._tab_item(self, tab_id)
        finally:
            self.setUpdatesEnabled(True)
            self._building = False
        self.verticalScrollBar().setValue(scroll)
        self._show_cursor()
        self.update_current()
        self._check_spinner()

    def _hide_pins(self):
        """The space's pinned tabs hidden (Zen's chevron), the selected one
        (and its folders) kept."""
        current = self.manager.current_id()

        def walk(item):
            keep = item.data(0, ID_ROLE) == current
            for i in range(item.childCount()):
                keep = walk(item.child(i)) or keep
            item.setHidden(not keep)
            return keep

        for i in range(self.topLevelItemCount()):
            walk(self.topLevelItem(i))

    def _add_items(self, parent, ids, store):
        for item_id in ids:
            if item_id in store.folders:
                folder = store.folders[item_id]
                item = QTreeWidgetItem(parent if parent is not None else self)
                item.setData(0, ID_ROLE, item_id)
                item.setData(0, KIND_ROLE, "folder")
                item.setText(0, folder.name)
                count = len(store.folder_tabs(item_id))
                item.setToolTip(0, f"{store.folder_path(item_id)} — "
                                   f"{count} tab{'s' if count != 1 else ''}")
                item.setFlags(Qt.ItemFlag.ItemIsEnabled
                              | Qt.ItemFlag.ItemIsDragEnabled
                              | Qt.ItemFlag.ItemIsDropEnabled)
                self.items[item_id] = item
                self._add_items(item, folder.children, store)
                item.setExpanded(True)
                if folder.collapsed:
                    current = self.manager.current_id()
                    for i in range(item.childCount() - 1, -1, -1):
                        child = item.child(i)
                        if child.data(0, ID_ROLE) != current:
                            child.setHidden(True)
            else:
                self._tab_item(parent if parent is not None else self, item_id)

    def _tab_item(self, parent, tab_id):
        item = QTreeWidgetItem(parent)
        item.setData(0, ID_ROLE, tab_id)
        item.setData(0, KIND_ROLE, "tab")
        item.setFlags(Qt.ItemFlag.ItemIsEnabled | Qt.ItemFlag.ItemIsDragEnabled)
        self.items[tab_id] = item
        self._fill(item, tab_id)
        return item

    def _fill(self, item, tab_id):
        man = self.manager
        store = man.store
        if tab_id not in store.tabs:
            return
        item.setText(0, man.title(tab_id))
        tip = f"{man.title(tab_id)}\n{man.url(tab_id)}"
        if man.changed_from_pin(tab_id):
            tip += ("\n↺ pinned page: " + store.tabs[tab_id].pin_initial["url"]
                    + "\n(its icon on the left takes it back)")
        container = store.tabs[tab_id].container
        if container:
            tip += f"\nContainer: {container_tip(store, container)}"
        info = man.route_info(tab_id)
        tip += route_tip(info)
        item.setData(0, ROUTE_ROLE, route_mark(info))
        if man.state(tab_id) != "loaded":
            tip += "\n(asleep: it loads when selected)"
        item.setToolTip(0, tip)
        icon = man.icon(tab_id)
        if icon is not None:
            item.setIcon(0, icon)
        shown = None if default_container(store, container) \
            else container_color(store, container)
        item.setData(0, CONTAINER_ROLE, shown)

    def asleep(self, index):
        tab_id = index.data(ID_ROLE)
        return tab_id in self.manager.store.tabs \
            and self.manager.state(tab_id) != "loaded"

    def update_tab(self, tab_id):
        item = self.items.get(tab_id)
        if item is not None:
            self._fill(item, tab_id)
            self.viewport().update(self.visualItemRect(item))
        self._check_spinner()

    def update_current(self):
        current = self.manager.current_id()
        if self.cursor is not None and current != self._cursor_from:
            # Another tab was selected (a click, Alt+j): the mark has done.
            self._set_cursor(None)
        for tab_id, item in self.items.items():
            if item.data(0, KIND_ROLE) != "tab":
                continue
            on = tab_id == current
            if bool(item.data(0, CURRENT_ROLE)) != on:
                item.setData(0, CURRENT_ROLE, on)
                self._fill(item, tab_id)
        item = self.items.get(current)
        if item is not None:
            self.scrollToItem(item)

    def _check_spinner(self):
        loading = any(self.manager.loading(t) for t, item in self.items.items()
                      if item.data(0, KIND_ROLE) == "tab" and not item.isHidden())
        if loading and not self._spin.isActive():
            self._spin.start()
        elif not loading and self._spin.isActive():
            self._spin.stop()
            self.viewport().update()

    def _spin_tick(self):
        for tab_id, item in self.items.items():
            if item.data(0, KIND_ROLE) == "tab" and self.manager.loading(tab_id):
                self.viewport().update(self.visualItemRect(item))
        self._check_spinner()

    # --- the row's buttons (×/-, sound, back to the pinned page) -------------------

    def row_buttons(self, index, hover):
        """The buttons at a tab row's end: the sound when it plays, and on
        hover the × (a normal tab) or the - (a pinned one, unloaded and taken
        back to its page, as Zen's)."""
        tab_id = index.data(ID_ROLE)
        man = self.manager
        rec = man.store.tabs.get(tab_id)
        if rec is None:
            return []
        out = []
        if man.audible(tab_id):
            out.append("speaker")
        if hover:
            out.append("minus" if rec.pinned or rec.essential else "close")
        return out

    def _row_rect(self, item):
        return self.visualItemRect(item).adjusted(INSET, INSET, -INSET, -INSET)

    def _button_at(self, item, pos):
        """The name of the row button under pos (viewport coordinates); "reset"
        for the cap of a pinned tab on another page."""
        if item is None or item.data(0, KIND_ROLE) != "tab":
            return None
        row = self._row_rect(item)
        tab_id = item.data(0, ID_ROLE)
        if self.manager.changed_from_pin(tab_id) \
                and QRect(row.left(), row.top(), CAP, row.height()).contains(pos):
            return "reset"
        index = self.indexFromItem(item)
        right = row.right() - 6
        for name in reversed(self.row_buttons(index, True)):
            spot = QRect(right - 24, row.top() + (row.height() - 24) // 2, 24, 24)
            if spot.contains(pos):
                return name
            right -= 26
        return None

    def button_hovered(self, index, name):
        if self._mouse is None:
            return False
        item = self.itemFromIndex(index)
        return item is not None and self.itemAt(self._mouse) is item \
            and self._button_at(item, self._mouse) == name

    def pressed_button(self, index):
        if self._pressed is None:
            return None
        tab_id, name = self._pressed
        return name if index.data(ID_ROLE) == tab_id else None

    def clear_rect(self, rect):
        """Where the line's Clear button is."""
        return QRect(rect.right() - INSET - 58, rect.top(), 58, rect.height())

    def _press_button(self, tab_id, name):
        man = self.manager
        if name in ("close", "minus"):
            self.sidebar.act(man.close, tab_id)
        elif name == "reset":
            self.sidebar.act(man.reset_pin, tab_id)
        elif name == "speaker":
            tab = man.objs.get(tab_id)
            if tab is not None:
                try:
                    tab.audio.set_muted(not tab.audio.is_muted())
                except Exception:  # noqa: BLE001 - no audio on this page
                    pass
            self.sidebar.done()

    # --- the keyboard's cursor ----------------------------------------------------

    def _rows(self):
        """The rows shown, top to bottom (not the line), with their keys."""
        rows = []

        def walk(item):
            if item.isHidden():
                return
            kind = item.data(0, KIND_ROLE)
            if kind in ("tab", "folder"):
                rows.append((item.data(0, ID_ROLE), item))
            elif kind == "newtab":
                rows.append(("newtab", item))
            for i in range(item.childCount()):
                walk(item.child(i))

        for i in range(self.topLevelItemCount()):
            walk(self.topLevelItem(i))
        return rows

    def _set_cursor(self, key):
        self.cursor = key
        self._show_cursor()

    def _show_cursor(self):
        """Mark the cursor's row (again, after a rebuild); forget a gone one."""
        found = None
        for key, item in self._rows():
            on = key == self.cursor
            if bool(item.data(0, CURSOR_ROLE)) != on:
                item.setData(0, CURSOR_ROLE, on)
            if on:
                found = item
        if found is None:
            self.cursor = None
        else:
            self.scrollToItem(found)

    def move_cursor(self, step):
        """Move the marked row by step rows (round at the ends); from the
        selected tab's row when there is none."""
        rows = self._rows()
        if not rows:
            return
        keys = [key for key, _item in rows]
        start = self.cursor if self.cursor in keys else self.manager.current_id()
        if start in keys:
            index = (keys.index(start) + step) % len(keys)
        else:
            index = 0 if step > 0 else len(keys) - 1
        self._cursor_from = self.manager.current_id()
        self._set_cursor(keys[index])

    def open_cursor(self):
        """Do what a click on the marked row does: select its tab (waking a
        sleeping one), open or close its folder, or open a new tab. False when
        no row is marked."""
        item = dict(self._rows()).get(self.cursor)
        if item is None:
            return False
        if item.data(0, KIND_ROLE) != "folder":
            self._set_cursor(None)    # the selected row shows where it went
        self._clicked(item, 0)
        return True

    # --- clicks ----------------------------------------------------------------

    def _clicked(self, item, _column):
        kind = item.data(0, KIND_ROLE)
        if kind == "tab":
            self.sidebar.act(self.manager.select, item.data(0, ID_ROLE))
        elif kind == "folder":
            self.sidebar.act(self.manager.toggle_folder, item.data(0, ID_ROLE))
        elif kind == "newtab":
            self.manager.tb.tabopen(qb.conf().url.default_page,
                                    background=False, related=False)
            self.sidebar.done()

    def mousePressEvent(self, event):
        pos = event.position().toPoint()
        item = self.itemAt(pos)
        if event.button() == Qt.MouseButton.MiddleButton:
            if item is not None and item.data(0, KIND_ROLE) == "tab":
                self.sidebar.act(self.manager.close, item.data(0, ID_ROLE))
                event.accept()
                return
        if event.button() == Qt.MouseButton.LeftButton:
            name = self._button_at(item, pos)
            if name is not None:
                self._pressed = (item.data(0, ID_ROLE), name)
                self.viewport().update(self.visualItemRect(item))
                event.accept()
                return
            if item is not None and item.data(0, KIND_ROLE) == "separator" \
                    and self.clear_rect(self.visualItemRect(item)).contains(pos):
                self.sidebar.act(self.manager.clear_space)
                event.accept()
                return
        super().mousePressEvent(event)

    def mouseMoveEvent(self, event):
        old = self._mouse
        self._mouse = event.position().toPoint()
        for point in (old, self._mouse):
            if point is not None:
                item = self.itemAt(point)
                if item is not None:
                    self.viewport().update(self.visualItemRect(item))
        super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event):
        if self._pressed is not None and event.button() == Qt.MouseButton.LeftButton:
            tab_id, name = self._pressed
            self._pressed = None
            pos = event.position().toPoint()
            item = self.itemAt(pos)
            if item is not None and item.data(0, ID_ROLE) == tab_id \
                    and self._button_at(item, pos) == name:
                self._press_button(tab_id, name)
            self.viewport().update()
            event.accept()
            return
        super().mouseReleaseEvent(event)

    def leaveEvent(self, event):
        self._mouse = None
        self.viewport().update()
        super().leaveEvent(event)

    def _menu(self, pos):
        item = self.itemAt(pos)
        menus = Menus(self.sidebar)
        at = self.viewport().mapToGlobal(pos)
        if item is None:
            menus.background(at)
        elif item.data(0, KIND_ROLE) == "tab":
            menus.tab(item.data(0, ID_ROLE), at)
        elif item.data(0, KIND_ROLE) == "folder":
            menus.folder(item.data(0, ID_ROLE), at)
        elif item.data(0, KIND_ROLE) == "separator":
            menus.separator(at)
        else:
            menus.background(at)

    # --- drag and drop ---------------------------------------------------------

    def mimeTypes(self):
        return [MIME]

    def mimeData(self, items):
        if not items:
            return QMimeData()
        return _mime(items[0].data(0, ID_ROLE))

    def supportedDropActions(self):
        return Qt.DropAction.MoveAction

    def startDrag(self, actions):
        self.sidebar.essentials.drag_started()
        try:
            super().startDrag(actions)
        finally:
            self.sidebar.essentials.drag_ended()

    def dragEnterEvent(self, event):
        if event.mimeData().hasFormat(MIME):
            event.acceptProposedAction()
        else:
            event.ignore()

    def dragMoveEvent(self, event):
        super().dragMoveEvent(event)
        if event.mimeData().hasFormat(MIME):
            event.setDropAction(Qt.DropAction.MoveAction)
            event.accept()

    def dropEvent(self, event):
        item_id = _dropped_id(event)
        event.setDropAction(Qt.DropAction.IgnoreAction)
        event.accept()
        if item_id is None:
            return
        place = self._drop_place(self.itemAt(event.position().toPoint()),
                                 self.dropIndicatorPosition(), item_id)
        if place is None:
            return
        where, kwargs = place
        self.sidebar.act(self.manager.move_item, item_id, where, **kwargs)

    def _drop_place(self, target, indicator, item_id):
        """(where, before/after/index) for a drop, or None for no move."""
        store = self.manager.store
        space = store.active
        pos = QAbstractItemView.DropIndicatorPosition
        if target is None:
            if item_id in store.folders:
                return model.pinned_of(space), {}
            return model.normal_of(space), {}
        kind = target.data(0, KIND_ROLE)
        target_id = target.data(0, ID_ROLE)
        if target_id == item_id:
            return None
        if kind in ("separator", "newtab"):
            if indicator == pos.AboveItem and kind == "separator" \
                    or item_id in store.folders:
                return model.pinned_of(space), {}
            return model.normal_of(space), {"index": 0}
        if kind == "folder":
            folder = store.folders[target_id]
            if indicator == pos.OnItem:
                return model.folder_of(target_id), {}
            if indicator == pos.BelowItem and folder.children \
                    and not folder.collapsed:
                return model.folder_of(target_id), {"index": 0}
            where = store.where(target_id)
            if indicator == pos.AboveItem:
                return where, {"before": target_id}
            return where, {"after": target_id}
        where = store.where(target_id)
        if item_id in store.folders and where[0] not in ("pinned", "folder"):
            return model.pinned_of(space), {}
        if where == model.ESSENTIALS:
            where = model.pinned_of(space)
        if indicator == pos.AboveItem:
            return where, {"before": target_id}
        return where, {"after": target_id}


# --- the Essentials --------------------------------------------------------------------

class TileDelegate(QStyledItemDelegate):

    """An Essential as Zen draws it: a rounded 46px tile; the selected one a
    plate over its favicon's blurred glow (zen.theme.essentials-favicon-bg),
    the icon in the middle."""

    def __init__(self, view):
        super().__init__(view)
        self.view = view
        self._tints = {}

    def sizeHint(self, option, index):
        return self.view.cell()

    def _tint(self, icon):
        key = icon.cacheKey()
        if key not in self._tints:
            image = icon.pixmap(QSize(16, 16)).toImage()
            r = g = b = n = 0
            for y in range(image.height()):
                for x in range(image.width()):
                    c = image.pixelColor(x, y)
                    if c.alpha() > 128 and not (c.red() > 240 and c.green() > 240
                                                and c.blue() > 240):
                        r, g, b, n = r + c.red(), g + c.green(), b + c.blue(), n + 1
            self._tints[key] = QColor(r // n, g // n, b // n) if n else None
        return self._tints[key]

    @guarded
    def paint(self, painter, option, index):
        look = self.view.sidebar.look
        painter.save()
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        rect = option.rect.adjusted(TILE_INSET, TILE_INSET, -TILE_INSET,
                                    -TILE_INSET)
        path = _rounded(rect, RADIUS)
        current = bool(index.data(CURRENT_ROLE))
        hover = bool(option.state & QStyle.StateFlag.State_MouseOver)
        icon = index.data(Qt.ItemDataRole.DecorationRole)
        has_icon = icon is not None and not icon.isNull()
        if current:
            tint = self._tint(icon) if has_icon else None
            glow = QColor(tint) if tint is not None else QColor(look.accent)
            glow.setAlphaF(0.85)
            painter.fillPath(path, glow)
            plate = _rounded(QRectF(rect).adjusted(2, 2, -2, -2), RADIUS - 2)
            painter.fillPath(plate, look.essential_hover if hover
                             else look.essential)
        else:
            painter.fillPath(path, look.tile_hover if hover else look.field)
        color = index.data(CONTAINER_ROLE)
        if color:
            bar = QRectF(rect.center().x() - 7, rect.bottom() - 5, 14, 2.5)
            painter.fillPath(_rounded(bar, 1.2), QColor(color))
        mark = index.data(ROUTE_ROLE)
        if mark:
            draw_route_mark(painter, QRect(rect.right() - 13, rect.top() + 3, 11, 11),
                            mark, look, _ratio(self.view))
        if has_icon:
            icon.paint(painter, QRect(rect.center().x() - ICON // 2 + 1,
                                      rect.center().y() - ICON // 2 + 1,
                                      ICON, ICON))
        else:
            painter.setPen(look.text)
            painter.setFont(_font(QFont.Weight.DemiBold))
            painter.drawText(rect, Qt.AlignmentFlag.AlignCenter,
                             index.data(Qt.ItemDataRole.DisplayRole) or "?")
        painter.restore()


def essential_columns(count, width):
    """Zen's grid (vertical-tabs.css, ZenSpaceManager.mjs): the tiles share
    the width, four to a row at most; 5, 6 and 9 go three to a row."""
    fit = max(1, width // 44)
    if count in (5, 6, 9):
        columns = 3
    elif count <= 4:
        columns = max(1, count)
    else:
        columns = 4
    return max(1, min(columns, fit))


class EssentialsGrid(QListWidget):

    """The Essentials, as a grid of tiles."""

    def __init__(self, sidebar):
        super().__init__(sidebar)
        self.sidebar = sidebar
        self.manager = sidebar.manager
        self.items = {}
        self._dragging = False
        self._cell = QSize(48, TILE_CELL)
        self.setViewMode(QListView.ViewMode.IconMode)
        self.setFlow(QListView.Flow.LeftToRight)
        self.setWrapping(True)
        self.setResizeMode(QListView.ResizeMode.Adjust)
        self.setMovement(QListView.Movement.Static)
        self.setGridSize(self._cell)
        self.setIconSize(QSize(ICON, ICON))
        self.setUniformItemSizes(True)
        self.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.setSelectionMode(QAbstractItemView.SelectionMode.NoSelection)
        self.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.setVerticalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.setFrameShape(QListWidget.Shape.NoFrame)
        self.setSpacing(0)
        self.setMouseTracking(True)
        self.viewport().setAttribute(Qt.WidgetAttribute.WA_Hover, True)
        self.viewport().setAutoFillBackground(False)
        self.setAutoFillBackground(False)
        self.setStyleSheet("QListWidget { background: transparent; border: none; }")
        self.setDragEnabled(True)
        self.setAcceptDrops(True)
        self.setDragDropMode(QAbstractItemView.DragDropMode.DragDrop)
        self.setItemDelegate(TileDelegate(self))
        self.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.customContextMenuRequested.connect(self._menu)
        self.itemClicked.connect(
            lambda item: self.sidebar.act(self.manager.select,
                                          item.data(ID_ROLE)))

    def cell(self):
        return self._cell

    def rebuild(self):
        self.clear()
        self.items = {}
        for tab_id in self.manager.store.essentials:
            item = QListWidgetItem(self)
            item.setData(ID_ROLE, tab_id)
            item.setData(KIND_ROLE, "tab")
            item.setSizeHint(self._cell)
            item.setFlags(Qt.ItemFlag.ItemIsEnabled
                          | Qt.ItemFlag.ItemIsDragEnabled)
            self.items[tab_id] = item
            self._fill(item, tab_id)
        self.update_current()
        self._fit()

    def _fill(self, item, tab_id):
        man = self.manager
        if tab_id not in man.store.tabs:
            return
        icon = man.icon(tab_id)
        if icon is not None:
            item.setIcon(icon)
            item.setText("")
        else:
            item.setText((man.title(tab_id) or "?")[:1].upper())
        info = man.route_info(tab_id)
        item.setToolTip(f"{man.title(tab_id)}\n{man.url(tab_id)}" + route_tip(info))
        item.setData(ROUTE_ROLE, route_mark(info))
        item.setTextAlignment(Qt.AlignmentFlag.AlignCenter)
        container = man.store.tabs[tab_id].container
        item.setData(CONTAINER_ROLE, None if default_container(
            man.store, container) else container_color(man.store, container))

    def update_tab(self, tab_id):
        item = self.items.get(tab_id)
        if item is not None:
            self._fill(item, tab_id)

    def update_current(self):
        current = self.manager.current_id()
        for tab_id, item in self.items.items():
            item.setData(CURRENT_ROLE, tab_id == current)

    def _fit(self):
        count = len(self.items)
        shown = count > 0 or self._dragging
        self.setVisible(shown)
        if not shown:
            return
        width = max(1, self.viewport().width() or (self.width() or 200))
        columns = essential_columns(max(count, 4 if self._dragging else 1), width)
        cell = QSize(max(1, width // columns), TILE_CELL)
        if cell != self._cell:
            self._cell = cell
            self.setGridSize(cell)
            for item in self.items.values():
                item.setSizeHint(cell)
        rows = max(1, math.ceil(max(count, 1) / columns))
        self.setFixedHeight(rows * TILE_CELL + 2)

    def resizeEvent(self, event):
        super().resizeEvent(event)
        self._fit()

    def drag_started(self):
        self._dragging = True
        self._fit()

    def drag_ended(self):
        self._dragging = False
        self._fit()

    def _menu(self, pos):
        item = self.itemAt(pos)
        if item is not None:
            Menus(self.sidebar).tab(item.data(ID_ROLE),
                                    self.viewport().mapToGlobal(pos))

    def mousePressEvent(self, event):
        if event.button() == Qt.MouseButton.MiddleButton:
            item = self.itemAt(event.position().toPoint())
            if item is not None:
                self.sidebar.act(self.manager.close, item.data(ID_ROLE))
                event.accept()
                return
        super().mousePressEvent(event)

    def mimeTypes(self):
        return [MIME]

    def mimeData(self, items):
        if not items:
            return QMimeData()
        return _mime(items[0].data(ID_ROLE))

    def supportedDropActions(self):
        return Qt.DropAction.MoveAction

    def dragEnterEvent(self, event):
        if event.mimeData().hasFormat(MIME):
            event.acceptProposedAction()
        else:
            event.ignore()

    def dragMoveEvent(self, event):
        if event.mimeData().hasFormat(MIME):
            event.setDropAction(Qt.DropAction.MoveAction)
            event.accept()

    def dropEvent(self, event):
        item_id = _dropped_id(event)
        event.setDropAction(Qt.DropAction.IgnoreAction)
        event.accept()
        if item_id is None or item_id in self.manager.store.folders:
            return
        target = self.itemAt(event.position().toPoint())
        before = target.data(ID_ROLE) if target is not None else None
        if before == item_id:
            return
        self.sidebar.act(self.manager.move_item, item_id, model.ESSENTIALS,
                         before=before)


# --- the spaces at the bottom ------------------------------------------------------------

class SpaceButton(QToolButton):

    """One space in the strip, as Zen's: its icon (an emoji 12px, Zen's icon
    14px, else a dot), the shown one in full color, the others gray and
    faded; the hover background. Tabs dropped on it move there."""

    def __init__(self, bar, uuid):
        super().__init__(bar)
        self.bar = bar
        self.uuid = uuid
        self._hover = False
        self.setCheckable(True)
        self.setFixedSize(SPACE_BUTTON, SPACE_BUTTON)
        self.setFocusPolicy(Qt.FocusPolicy.NoFocus)
        self.setAcceptDrops(True)
        self.setContextMenuPolicy(Qt.ContextMenuPolicy.CustomContextMenu)
        self.customContextMenuRequested.connect(
            lambda pos: Menus(bar.sidebar).space(self.uuid, at=self))
        self.clicked.connect(
            lambda: bar.sidebar.act(bar.manager.switch, self.uuid))

    def enterEvent(self, event):
        self._hover = True
        self.update()
        super().enterEvent(event)

    def leaveEvent(self, event):
        self._hover = False
        self.update()
        super().leaveEvent(event)

    @guarded
    def paintEvent(self, event):
        store = self.bar.manager.store
        if self.uuid not in [s.uuid for s in store.spaces]:
            return
        space = store.space(self.uuid)
        look = self.bar.sidebar.look
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        rect = self.rect()
        active = self.isChecked()
        if self._hover:
            p.fillPath(_rounded(rect, BUTTON_RADIUS), look.field)
        if not (active or self._hover):
            p.setOpacity(0.7)
        ratio = _ratio(self)
        if icons.zen_icon_name(space.icon):
            draw_space_icon(p, QRectF(rect), space,
                            look.icon if active else look.text, 14, ratio,
                            gray=not active and not self._hover)
        elif show_icon(space.icon):
            draw_space_icon(p, QRectF(rect), space, look.text, 12, ratio,
                            gray=not active and not self._hover)
        else:
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(look.text if active else look.dot)
            p.drawEllipse(QPointF(rect.center()) + QPointF(0.5, 0.5), 4, 4)
        p.end()

    def dragEnterEvent(self, event):
        if event.mimeData().hasFormat(MIME):
            event.acceptProposedAction()

    def dropEvent(self, event):
        item_id = _dropped_id(event)
        event.setDropAction(Qt.DropAction.IgnoreAction)
        event.accept()
        if item_id is not None:
            self.bar.sidebar.act(self.bar.manager.to_space, item_id, self.uuid)


class SpaceBar(QWidget):

    """Zen's bottom row: the spaces in the middle, "+" at the end (a new
    space, folder or tab)."""

    def __init__(self, sidebar):
        super().__init__(sidebar)
        self.sidebar = sidebar
        self.manager = sidebar.manager
        self.buttons = []
        self.layout_ = QHBoxLayout(self)
        self.layout_.setContentsMargins(0, 4, 0, 0)
        self.layout_.setSpacing(3)

    def rebuild(self):
        while self.layout_.count():
            item = self.layout_.takeAt(0)
            widget = item.widget()
            if widget is not None:
                widget.deleteLater()
        self.buttons = []
        store = self.manager.store
        self.layout_.addSpacing(BUTTON)       # balances the "+"
        self.layout_.addStretch(1)
        for number, space in enumerate(store.spaces, start=1):
            button = SpaceButton(self, space.uuid)
            tip = f"{number}: {space.name}"
            what = space_container_tip(store, space)
            if what:
                tip += f" ({what})"
            button.setToolTip(tip)
            button.setChecked(space.uuid == store.active)
            self.layout_.addWidget(button)
            self.buttons.append(button)
        self.layout_.addStretch(1)
        add = FlatButton(self, self.sidebar, "plus", "New space, folder or tab")
        add.clicked.connect(lambda: self._add_menu(add))
        self.layout_.addWidget(add)

    def _add_menu(self, button):
        side = self.sidebar
        menus = Menus(side)
        menu = ZenMenu(side.look, parent=side)
        menu.addAction("New space…", lambda *_: menus.ask_new_space())
        menu.addAction("New folder…", lambda *_: menus._ask(
            "New folder name:", "", self.manager.new_folder))
        menu.addSeparator()
        menu.addAction("New tab", lambda *_: side.command("cmd-set-text -s :open -t"))
        menu.exec(button.mapToGlobal(QPoint(0, -menu.sizeHint().height())))

    def wheelEvent(self, event):
        angle = event.angleDelta()
        delta = angle.y() if abs(angle.y()) >= abs(angle.x()) else angle.x()
        if delta:
            self.sidebar.switch_by(-1 if delta > 0 else 1)


# --- menus ------------------------------------------------------------------------------

class ZenMenu(QMenu):

    """A menu in the space's colors, rounded as Zen's."""

    def __init__(self, look, title="", parent=None):
        super().__init__(title, parent)
        self.look = look
        self.setStyleSheet(look.menu_css())
        self.setWindowFlags(self.windowFlags()
                            | Qt.WindowType.FramelessWindowHint
                            | Qt.WindowType.NoDropShadowWindowHint)
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground)

    def addMenu(self, title):  # noqa: N802 - Qt's name
        sub = ZenMenu(self.look, title, self)
        self.addAction(sub.menuAction())
        return sub


def _swatch(rgb, size=16, ring=None):
    pix = QPixmap(size, size)
    pix.fill(Qt.GlobalColor.transparent)
    p = QPainter(pix)
    p.setRenderHint(QPainter.RenderHint.Antialiasing)
    p.setPen(QPen(ring, 1.4) if ring is not None else Qt.PenStyle.NoPen)
    p.setBrush(_rgba(rgb))
    p.drawEllipse(QRectF(1.5, 1.5, size - 3, size - 3))
    p.end()
    return pix


def _gradient_swatch(colors, size=16):
    pix = QPixmap(size, size)
    pix.fill(Qt.GlobalColor.transparent)
    p = QPainter(pix)
    p.setRenderHint(QPainter.RenderHint.Antialiasing)
    grad = QLinearGradient(0, 0, size, size)
    for i, rgb in enumerate(colors):
        grad.setColorAt(i / max(1, len(colors) - 1), _rgba(rgb))
    p.setPen(Qt.PenStyle.NoPen)
    p.setBrush(QBrush(grad))
    p.drawEllipse(QRectF(1.5, 1.5, size - 3, size - 3))
    p.end()
    return pix


class Menus:

    """The right-click menus (and the prompts behind their items)."""

    def __init__(self, sidebar):
        self.sidebar = sidebar
        self.man = sidebar.manager
        self.store = sidebar.manager.store

    def _new(self):
        return ZenMenu(self.sidebar.look, parent=self.sidebar)

    def _act(self, fn, *args, **kwargs):
        return lambda *_: self.sidebar.act(fn, *args, **kwargs)

    def _ask(self, title, default, fn, *args):
        def answered(text):
            if text is not None:
                self.sidebar.act(fn, *args, text)
        qb.ask_text(title, answered, default=default)

    def _show(self, menu, at):
        if isinstance(at, QWidget):
            menu.exec(at.mapToGlobal(at.rect().bottomLeft()))
        else:
            menu.exec(at)

    # --- a tab -------------------------------------------------------------

    def tab(self, tab_id, at):
        man, store = self.man, self.store
        rec = store.tabs[tab_id]
        menu = self._new()
        if man.current_id() != tab_id:
            menu.addAction("Go to tab", self._act(man.select, tab_id))
        if rec.essential:
            menu.addAction("Remove from Essentials",
                           self._act(man.set_essential, tab_id, False))
        else:
            menu.addAction("Unpin" if rec.pinned else "Pin",
                           self._act(man.toggle_pin, tab_id))
            menu.addAction("Add to Essentials",
                           self._act(man.set_essential, tab_id, True))
            folders = menu.addMenu("Move to folder")
            space = rec.space
            for folder_id in self._folders_of(space):
                folders.addAction(store.folder_path(folder_id), self._act(
                    man.move_item, tab_id, model.folder_of(folder_id)))
            if rec.folder:
                folders.addAction("(no folder)", self._act(
                    man.move_item, tab_id, model.pinned_of(space)))
            folders.addSeparator()
            folders.addAction("New folder…", lambda *_: self._ask(
                "New folder name:", "", lambda name: man.new_folder(
                    name, with_tab=tab_id)))
            spaces = menu.addMenu("Move to space")
            for space_ in store.spaces:
                if space_.uuid != rec.space:
                    action = spaces.addAction(space_.name, self._act(
                        man.to_space, tab_id, space_.uuid))
                    self._space_icon(action, space_)
        self._container_menu(menu.addMenu("Open in container"), rec.container,
                             lambda c: man.set_container(tab_id, c),
                             temporary="New temporary container")
        if man.app.routes.enabled:
            self._route_menu(menu.addMenu("VPN, Tor and DNS"), tab_id, rec)
        menu.addSeparator()
        menu.addAction("Rename…", lambda *_: self._ask(
            "Tab name (empty: the page's own):", rec.static_label or
            man.title(tab_id), man.rename_tab, tab_id))
        if rec.static_label:
            menu.addAction("Use the page's name",
                           self._act(man.rename_tab, tab_id, ""))
        if man.changed_from_pin(tab_id):
            menu.addAction("Back to the pinned page",
                           self._act(man.reset_pin, tab_id))
            menu.addAction("Make this the pinned page",
                           self._act(man.replace_pin, tab_id))
        if man.state(tab_id) == "loaded":
            menu.addAction("Unload", self._act(man.unload, tab_id))
        menu.addSeparator()
        menu.addAction("Unload and reset" if rec.pinned or rec.essential
                       else "Close", self._act(man.close, tab_id))
        self._show(menu, at)

    def _space_icon(self, action, space):
        look = self.sidebar.look
        pix = space_pixmap(space, look.text_solid, 16, 1.0)
        if pix is not None:
            action.setIcon(QIcon(pix))
        elif show_icon(space.icon):
            action.setText(f"{show_icon(space.icon)}  {space.name}")

    def _folders_of(self, space):
        out = []

        def walk(ids):
            for item in ids:
                if item in self.store.folders:
                    out.append(item)
                    walk(self.store.folders[item].children)
        walk(self.store.space(space).pinned)
        return out

    def _route_menu(self, menu, tab_id, rec):
        """This tab through a VPN (an .ovpn of the VPN folder), Tor, custom
        DNS (the hosts file's entries), or direct."""
        routes = self.man.app.routes
        names = route.vpn_names(routes.folder)
        for name in names:
            way = route.VPN_PREFIX + name
            action = menu.addAction(f"VPN {name}", self._act(self.man.set_route, tab_id, way))
            action.setCheckable(True)
            action.setChecked(rec.route == way)
        if not names:
            empty = menu.addAction(f"No VPN: put .ovpn files in {routes.folder}")
            empty.setEnabled(False)
        tor = menu.addAction("Tor", self._act(self.man.set_route, tab_id, route.TOR))
        tor.setCheckable(True)
        tor.setChecked(rec.route == route.TOR)
        dns = menu.addAction("Custom DNS", self._act(self.man.set_route, tab_id, route.DNS))
        dns.setCheckable(True)
        dns.setChecked(rec.route == route.DNS)
        menu.addSeparator()
        off = menu.addAction("Direct (no VPN, no Tor, no custom DNS)",
                             self._act(self.man.set_route, tab_id, route.DIRECT))
        off.setEnabled(bool(rec.route))

    def _container_menu(self, menu, current, choose, temporary):
        # No "no container": a tab without one gets a temporary one.
        for identity in self.store.containers:
            action = menu.addAction(identity["name"], self._act(
                choose, identity["userContextId"]))
            action.setCheckable(True)
            action.setChecked(identity["userContextId"] == current)
            action.setIcon(QIcon(_swatch(theme.parse_color(
                model.COLOR_HEX.get(identity["color"], "#8f8f9d")), 14)))
        menu.addSeparator()
        if isinstance(current, int) and current < 0:
            here = menu.addAction(self.store.container_name(current))
            here.setCheckable(True)
            here.setChecked(True)
            here.setEnabled(False)
        temp = menu.addAction(temporary, self._act(choose, model.NEW_TEMPORARY))
        temp.setCheckable(True)
        temp.setChecked(current == model.NEW_TEMPORARY or current == 0)
        temp.setIcon(QIcon(_swatch((255, 255, 255), 14)))
        temp.setToolTip("Kept in memory only: its cookies and logins go "
                        "when its last tab closes.")
        menu.addSeparator()

        def made(name):
            identity = self.man.new_container(name)
            choose(identity["userContextId"])
        menu.addAction("New container…", lambda *_: self._ask(
            "New container name:", "", made))

    def _icon_menu(self, menu, choose):
        for icon in ICON_CHOICES:
            menu.addAction(icon, self._act(choose, icon))
        names = icons.zen_icon_names()
        if names:
            zen = menu.addMenu("Zen's icons")
            color = self.sidebar.look.text_solid.name()
            for name in names:
                action = zen.addAction(name.replace("-", " "), self._act(
                    choose, icons.zen_icon_text(name)))
                pix = icons.zen_pixmap(name, color, 16, 1.0)
                if pix is not None:
                    action.setIcon(QIcon(pix))
        menu.addSeparator()
        menu.addAction("Other…", lambda *_: self._ask(
            "Icon (an emoji or a letter):", "", choose))
        menu.addAction("No icon", self._act(choose, ""))

    def _color_menu(self, menu, uuid):
        """Zen's theme picker as a menu: its colors, as one color or a
        gradient (its analogous harmony), the intensity, a color of one's
        own, or none (also :ws-color)."""
        man = self.man
        space = self.store.space(uuid)
        old = space.theme if isinstance(space.theme, dict) else {}
        strength = theme.opacity_of(old)
        primary = theme.primary_entry(theme.colors_of(old))
        current = theme.parse_color(primary["c"]) if primary else None
        ring = self.sidebar.look.text_solid

        def single(rgb, light):
            return theme.make_theme([rgb], opacity=strength, lightness=light)

        def gradient(rgb, light):
            return theme.make_theme([rgb] + theme.harmony(rgb, "analogous"),
                                    opacity=strength, lightness=light,
                                    algorithm="analogous")

        groups = [("Colors", theme.PRESETS[:9]), ("Light", theme.PRESETS[9:18]),
                  ("Dark", theme.PRESETS[18:])]
        for title, presets in groups:
            sub = menu.addMenu(title) if title != "Colors" else menu
            for rgb, light in presets:
                number = theme.PRESETS.index((rgb, light)) + 1
                action = sub.addAction(f"{number}  {theme.hex_color(rgb)}",
                                       self._act(man.set_theme, uuid,
                                                 single(rgb, light)))
                action.setIcon(QIcon(_swatch(
                    rgb, ring=ring if rgb == current else None)))
        grads = menu.addMenu("Gradients")
        for rgb, light in theme.PRESETS:
            colors = [rgb] + theme.harmony(rgb, "analogous")
            action = grads.addAction(theme.hex_color(rgb), self._act(
                man.set_theme, uuid, gradient(rgb, light)))
            action.setIcon(QIcon(_gradient_swatch(colors)))
        menu.addSeparator()
        strong = menu.addMenu("Intensity")
        for value, label in INTENSITIES:
            action = strong.addAction(f"{label} ({int(value * 100)}%)",
                                      self._act(man.set_theme, uuid,
                                                theme.with_opacity(old, value)))
            action.setCheckable(True)
            action.setChecked(abs(value - strength) < 0.026)

        def custom(text):
            try:
                picked = theme.parse_colors(text)
            except ValueError as e:
                raise ModelError(str(e)) from None
            man.set_theme(uuid, theme.make_theme(
                [rgb for rgb, _l in picked], opacity=strength,
                lightness=picked[0][1] if picked else None))
        menu.addAction("Colors of my own…", lambda *_: self._ask(
            "Colors (#rrggbb; two or three make a gradient):",
            " ".join(theme.hex_color(theme.parse_color(e["c"]))
                     for e in theme.colors_of(old)), custom))
        no = menu.addAction("No color", self._act(
            man.set_theme, uuid, theme.with_opacity(
                {"type": "gradient", "gradientColors": [], "texture": 0},
                strength)))
        no.setCheckable(True)
        no.setChecked(current is None)

    # --- a folder ----------------------------------------------------------

    def folder(self, folder_id, at):
        man, store = self.man, self.store
        folder = store.folders[folder_id]
        menu = self._new()
        menu.addAction("Open" if folder.collapsed else "Close",
                       self._act(man.toggle_folder, folder_id))
        menu.addAction("New subfolder…", lambda *_: self._ask(
            "New folder name:", "", lambda name: man.new_folder(
                name, parent=folder_id)))
        menu.addAction("Rename…", lambda *_: self._ask(
            "Folder name:", folder.name,
            lambda name: man.edit_folder(folder_id, name=name)))
        self._icon_menu(menu.addMenu("Icon"),
                        lambda icon: man.edit_folder(folder_id, icon=icon))
        spaces = menu.addMenu("Move to space")
        for space in store.spaces:
            if space.uuid != folder.space:
                action = spaces.addAction(space.name, self._act(
                    man.to_space, folder_id, space.uuid))
                self._space_icon(action, space)
        menu.addAction("Close all folders", self._act(man.collapse_all))
        menu.addSeparator()
        menu.addAction("Unpack (keep its tabs)",
                       self._act(man.unpack_folder, folder_id))

        def delete():
            count = len(store.folder_tabs(folder_id))
            qb.confirm(f"Delete the folder {folder.name!r} and its "
                       f"{count} tabs?",
                       lambda: self.sidebar.act(man.delete_folder, folder_id))
        menu.addAction("Delete with its tabs…", delete)
        self._show(menu, at)

    # --- the line, the background --------------------------------------------

    def separator(self, at):
        menu = self._new()
        menu.addAction("Close all normal tabs", self._act(self.man.clear_space))
        self._show(menu, at)

    def background(self, at):
        menu = self._new()
        menu.addAction("New tab", lambda *_: self.man.tb.tabopen(
            qb.conf().url.default_page, background=False, related=False))
        menu.addAction("New folder…", lambda *_: self._ask(
            "New folder name:", "", self.man.new_folder))
        menu.addAction("Close all folders", self._act(self.man.collapse_all))
        sidebar = menu.addAction("Hide the sidebar", self._act(
            self.man.host.set_shown, False))
        sidebar.setToolTip(":ws-sidebar (Alt+A) brings it back")
        self._show(menu, at)

    # --- a space -------------------------------------------------------------

    def space(self, uuid, at):
        man, store = self.man, self.store
        space = store.space(uuid)
        menu = self._new()
        if uuid != store.active:
            menu.addAction("Show", self._act(man.switch, uuid))
        menu.addAction("Rename…", lambda *_: self._ask(
            "Space name:", space.name,
            lambda name: man.edit_space(uuid, name=name)))
        self._icon_menu(menu.addMenu("Icon"),
                        lambda icon: man.edit_space(uuid, icon=icon))
        self._color_menu(menu.addMenu("Colors"), uuid)
        self._container_menu(menu.addMenu("Container for new tabs"),
                             model.NEW_TEMPORARY if space.temporary
                             else space.container,
                             lambda c: man.edit_space(uuid, container=c),
                             temporary="A new temporary container for each tab")
        if space.pinned:
            menu.addAction("Show the pinned tabs" if space.collapsed_pins
                           else "Hide the pinned tabs",
                           self._act(man.toggle_pins, uuid))
        index = store.space_index(uuid)
        if index > 0:
            menu.addAction("Move left", self._act(man.move_space, uuid, -1))
        if index < len(store.spaces) - 1:
            menu.addAction("Move right", self._act(man.move_space, uuid, 1))
        menu.addSeparator()
        menu.addAction("New space…", lambda *_: self.ask_new_space())
        if len(store.spaces) > 1:
            def delete():
                count = len(store.space_tabs(uuid))
                qb.confirm(f"Delete the space {space.name!r} and its "
                           f"{count} tabs?",
                           lambda: self.sidebar.act(man.delete_space, uuid))
            menu.addAction("Delete…", delete)
        self._show(menu, at)

    def ask_new_space(self):
        self._ask("New space name:", "", self.man.new_space)
