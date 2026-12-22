"""The sidebar's icons, drawn here in Zen's thin, rounded line style.

Zen's own UI icons (Nucleo) may not be copied, so these are drawn on a
16 x 16 grid with QPainter: arrows, reload, close, plus, a padlock, a folder,
a speaker and so on. Zen's space icons (MPL, icons/selectable/*.svg) are
painted from their files, in the text color.
"""

import functools
import os

from qutebrowser.qt.core import QByteArray, QPointF, QRectF, QSize, Qt
from qutebrowser.qt.gui import (QColor, QIcon, QImage, QPainter,
                                QPainterPath, QPen, QPixmap)

try:
    # qutebrowser has no wrapper for QtSvg (it runs on PyQt6). Imported now:
    # qutebrowser forgets what config.py imported once it has run.
    from PyQt6.QtSvg import QSvgRenderer
except ImportError:  # no QtSvg: Qt's SVG image plugin draws them
    QSvgRenderer = None

SELECTABLE = os.path.join(os.path.dirname(__file__), "icons", "selectable")
ZEN_ICON_PREFIX = "chrome://browser/skin/zen-icons/selectable/"


def _pen(color, width=1.5):
    pen = QPen(QColor(color), width)
    pen.setCapStyle(Qt.PenCapStyle.RoundCap)
    pen.setJoinStyle(Qt.PenJoinStyle.RoundJoin)
    return pen


def _arrow(p, left):
    sign = -1 if left else 1
    path = QPainterPath()
    path.moveTo(8 - 5 * sign, 8)
    path.lineTo(8 + 5 * sign, 8)
    path.moveTo(8 + 1 * sign, 4)
    path.lineTo(8 + 5 * sign, 8)
    path.lineTo(8 + 1 * sign, 12)
    p.drawPath(path)


def _reload(p):
    path = QPainterPath()
    path.arcMoveTo(QRectF(3, 3, 10, 10), 60)
    path.arcTo(QRectF(3, 3, 10, 10), 60, 300)
    p.drawPath(path)
    head = QPainterPath()
    head.moveTo(10.2, 2.4)
    head.lineTo(10.6, 4.9)
    head.lineTo(8.1, 5.4)
    p.drawPath(head)


def _cross(p, size=4.0):
    p.drawLine(QPointF(8 - size, 8 - size), QPointF(8 + size, 8 + size))
    p.drawLine(QPointF(8 + size, 8 - size), QPointF(8 - size, 8 + size))


def _plus(p):
    p.drawLine(QPointF(8, 3), QPointF(8, 13))
    p.drawLine(QPointF(3, 8), QPointF(13, 8))


def _lock(p, open_):
    body = QPainterPath()
    body.addRoundedRect(QRectF(3.5, 7, 9, 6.5), 1.6, 1.6)
    p.drawPath(body)
    shackle = QPainterPath()
    if open_:
        shackle.moveTo(5.5, 7)
        shackle.lineTo(5.5, 5)
        shackle.arcTo(QRectF(5.5, 2.5, 5, 5), 180, -180)
    else:
        shackle.moveTo(5.5, 7)
        shackle.lineTo(5.5, 5.2)
        shackle.arcTo(QRectF(5.5, 2.7, 5, 5), 180, -180)
        shackle.lineTo(10.5, 7)
    p.drawPath(shackle)


def _info(p):
    p.drawEllipse(QRectF(2.5, 2.5, 11, 11))
    p.drawLine(QPointF(8, 7.3), QPointF(8, 11))
    p.drawPoint(QPointF(8, 5.1))


def _folder(p, open_, color):
    path = QPainterPath()
    path.moveTo(2, 4.5)
    path.quadTo(2, 3, 3.5, 3)
    path.lineTo(6.2, 3)
    path.lineTo(7.7, 4.6)
    path.lineTo(12.5, 4.6)
    path.quadTo(14, 4.6, 14, 6.1)
    path.lineTo(14, 11.5)
    path.quadTo(14, 13, 12.5, 13)
    path.lineTo(3.5, 13)
    path.quadTo(2, 13, 2, 11.5)
    path.closeSubpath()
    fill = QColor(color)
    fill.setAlphaF(0.22 if open_ else 0.12)
    p.fillPath(path, fill)
    p.drawPath(path)
    if open_:
        flap = QPainterPath()
        flap.moveTo(2.4, 12.6)
        flap.lineTo(4.4, 7.4)
        flap.lineTo(14.6, 7.4)
        flap.lineTo(12.8, 12.6)
        p.drawPath(flap)


def _chevron(p, down):
    path = QPainterPath()
    if down:
        path.moveTo(4.5, 6.5)
        path.lineTo(8, 10)
        path.lineTo(11.5, 6.5)
    else:
        path.moveTo(6.5, 4.5)
        path.lineTo(10, 8)
        path.lineTo(6.5, 11.5)
    p.drawPath(path)


def _speaker(p, muted):
    body = QPainterPath()
    body.moveTo(2.5, 6.2)
    body.lineTo(5, 6.2)
    body.lineTo(8.3, 3.3)
    body.lineTo(8.3, 12.7)
    body.lineTo(5, 9.8)
    body.lineTo(2.5, 9.8)
    body.closeSubpath()
    p.drawPath(body)
    if muted:
        p.drawLine(QPointF(10.5, 6), QPointF(14, 10))
        p.drawLine(QPointF(14, 6), QPointF(10.5, 10))
    else:
        wave = QPainterPath()
        wave.arcMoveTo(QRectF(7, 5, 6, 6), -50)
        wave.arcTo(QRectF(7, 5, 6, 6), -50, 100)
        wave.arcMoveTo(QRectF(6, 2.5, 10, 11), -50)
        wave.arcTo(QRectF(6, 2.5, 10, 11), -50, 100)
        p.drawPath(wave)


def _dots(p):
    pen = p.pen()
    pen.setWidthF(2.2)
    p.setPen(pen)
    for x in (4, 8, 12):
        p.drawPoint(QPointF(x, 8))


def _sidebar(p):
    frame = QPainterPath()
    frame.addRoundedRect(QRectF(2, 3, 12, 10), 2, 2)
    p.drawPath(frame)
    p.drawLine(QPointF(6, 3), QPointF(6, 13))


def _reset(p):
    path = QPainterPath()
    path.moveTo(4, 5)
    path.lineTo(9.5, 5)
    path.arcTo(QRectF(7, 5, 6, 6), 90, -180)
    path.lineTo(5, 11)
    p.drawPath(path)
    head = QPainterPath()
    head.moveTo(6, 3)
    head.lineTo(4, 5)
    head.lineTo(6, 7)
    p.drawPath(head)


def _menu(p):
    for y in (4.5, 8, 11.5):
        p.drawLine(QPointF(3, y), QPointF(13, y))


def _copy(p):
    back = QPainterPath()
    back.addRoundedRect(QRectF(5.5, 5.5, 8, 8), 1.8, 1.8)
    p.drawPath(back)
    front = QPainterPath()
    front.moveTo(10.5, 3.6)
    front.quadTo(10.3, 2.5, 9, 2.5)
    front.lineTo(4, 2.5)
    front.quadTo(2.5, 2.5, 2.5, 4)
    front.lineTo(2.5, 9)
    front.quadTo(2.5, 10.4, 3.6, 10.5)
    p.drawPath(front)


def _dart(p, color):
    path = QPainterPath()
    path.moveTo(3, 4.5)
    path.lineTo(8, 12)
    path.lineTo(13, 4.5)
    path.lineTo(8, 7.5)
    path.closeSubpath()
    p.fillPath(path, QColor(color))


def _broom(p):
    p.drawLine(QPointF(12.5, 2.5), QPointF(8, 7))
    path = QPainterPath()
    path.moveTo(6.5, 6.5)
    path.lineTo(9.5, 9.5)
    path.lineTo(7, 13.5)
    path.lineTo(2.5, 9)
    path.closeSubpath()
    p.drawPath(path)


def _shield(p, color):
    """A VPN: a shield with a tick."""
    path = QPainterPath()
    path.moveTo(8, 1.8)
    path.cubicTo(9.9, 3.1, 11.7, 3.6, 13.3, 3.6)
    path.lineTo(13.3, 7.6)
    path.cubicTo(13.3, 10.9, 11.1, 13.1, 8, 14.3)
    path.cubicTo(4.9, 13.1, 2.7, 10.9, 2.7, 7.6)
    path.lineTo(2.7, 3.6)
    path.cubicTo(4.3, 3.6, 6.1, 3.1, 8, 1.8)
    path.closeSubpath()
    fill = QColor(color)
    fill.setAlphaF(fill.alphaF() * 0.25)
    p.fillPath(path, fill)
    p.drawPath(path)
    tick = QPainterPath()
    tick.moveTo(5.5, 8.1)
    tick.lineTo(7.3, 9.9)
    tick.lineTo(10.6, 6.3)
    p.drawPath(tick)


def _onion(p, color):
    """Tor: an onion, its layers and its sprout."""
    bulb = QPainterPath()
    bulb.moveTo(8, 4.4)
    bulb.cubicTo(11.7, 5.8, 13.4, 8.3, 13.1, 10.7)
    bulb.cubicTo(12.8, 13, 10.7, 14.3, 8, 14.3)
    bulb.cubicTo(5.3, 14.3, 3.2, 13, 2.9, 10.7)
    bulb.cubicTo(2.6, 8.3, 4.3, 5.8, 8, 4.4)
    bulb.closeSubpath()
    fill = QColor(color)
    fill.setAlphaF(fill.alphaF() * 0.25)
    p.fillPath(bulb, fill)
    p.drawPath(bulb)
    pen = p.pen()
    thin = QPen(pen)
    thin.setWidthF(pen.widthF() * 0.75)
    p.setPen(thin)
    layer = QPainterPath()
    layer.moveTo(8, 7.2)
    layer.cubicTo(10, 8.3, 10.6, 9.7, 10.4, 11)
    layer.cubicTo(10.2, 12.2, 9.2, 12.9, 8, 12.9)
    layer.cubicTo(6.8, 12.9, 5.8, 12.2, 5.6, 11)
    layer.cubicTo(5.4, 9.7, 6, 8.3, 8, 7.2)
    p.drawPath(layer)
    p.drawEllipse(QRectF(7.1, 10.1, 1.8, 1.8))
    p.setPen(pen)
    sprout = QPainterPath()
    sprout.moveTo(8, 4.4)
    sprout.quadTo(8.1, 2.7, 9.9, 2.1)
    p.drawPath(sprout)


def _globe(p, color):
    """Custom DNS: a globe, its meridian and its parallels."""
    fill = QColor(color)
    fill.setAlphaF(fill.alphaF() * 0.25)
    ball = QPainterPath()
    ball.addEllipse(QRectF(2.5, 2.5, 11, 11))
    p.fillPath(ball, fill)
    p.drawPath(ball)
    p.drawEllipse(QRectF(5.6, 2.5, 4.8, 11))
    p.drawLine(QPointF(2.9, 6.2), QPointF(13.1, 6.2))
    p.drawLine(QPointF(2.9, 9.8), QPointF(13.1, 9.8))


_DRAW = {
    "vpn": lambda p, c: _shield(p, c),
    "tor": lambda p, c: _onion(p, c),
    "dns": lambda p, c: _globe(p, c),
    "back": lambda p, c: _arrow(p, True),
    "forward": lambda p, c: _arrow(p, False),
    "reload": lambda p, c: _reload(p),
    "stop": lambda p, c: _cross(p, 3.5),
    "close": lambda p, c: _cross(p, 5.0),
    "minus": lambda p, c: p.drawLine(QPointF(2.5, 8), QPointF(13.5, 8)),
    "menu": lambda p, c: _menu(p),
    "copy": lambda p, c: _copy(p),
    "dart-down": lambda p, c: _dart(p, c),
    "plus": lambda p, c: _plus(p),
    "lock": lambda p, c: _lock(p, False),
    "unlock": lambda p, c: _lock(p, True),
    "info": lambda p, c: _info(p),
    "folder": lambda p, c: _folder(p, False, c),
    "folder-open": lambda p, c: _folder(p, True, c),
    "chevron-down": lambda p, c: _chevron(p, True),
    "chevron-right": lambda p, c: _chevron(p, False),
    "speaker": lambda p, c: _speaker(p, False),
    "muted": lambda p, c: _speaker(p, True),
    "dots": lambda p, c: _dots(p),
    "sidebar": lambda p, c: _sidebar(p),
    "reset": lambda p, c: _reset(p),
    "clear": lambda p, c: _broom(p),
}


@functools.lru_cache(maxsize=512)
def pixmap(name, color, size=16, ratio=1.0, width=1.5):
    """An icon by name in a color (a "#rrggbb" or "#aarrggbb" text)."""
    pix = QPixmap(int(round(size * ratio)), int(round(size * ratio)))
    pix.fill(Qt.GlobalColor.transparent)
    pix.setDevicePixelRatio(ratio)
    p = QPainter(pix)
    p.setRenderHint(QPainter.RenderHint.Antialiasing)
    p.scale(size / 16, size / 16)
    p.setPen(_pen(color, width))
    p.setBrush(Qt.BrushStyle.NoBrush)
    draw = _DRAW.get(name)
    if draw is not None:
        draw(p, color)
    p.end()
    return pix


def icon(name, color, size=16, ratio=1.0):
    return QIcon(pixmap(name, color, size, ratio))


# --- Zen's space icons -----------------------------------------------------------

def zen_icon_name(icon_text):
    """The selectable icon a space's icon names ("…/selectable/skull.svg"
    gives "skull"), or None."""
    if not icon_text or not icon_text.startswith(ZEN_ICON_PREFIX):
        return None
    name = icon_text[len(ZEN_ICON_PREFIX):]
    if name.endswith(".svg"):
        name = name[:-4]
    if not name or "/" in name or not os.path.exists(
            os.path.join(SELECTABLE, name + ".svg")):
        return None
    return name


def zen_icon_names():
    try:
        return sorted(f[:-4] for f in os.listdir(SELECTABLE)
                      if f.endswith(".svg"))
    except OSError:
        return []


def zen_icon_text(name):
    return f"{ZEN_ICON_PREFIX}{name}.svg"


@functools.lru_cache(maxsize=256)
def zen_pixmap(name, color, size=16, ratio=1.0):
    """A Zen space icon in a color, or None when it can't be read."""
    try:
        with open(os.path.join(SELECTABLE, name + ".svg"), encoding="utf-8") as f:
            text = f.read()
    except OSError:
        return None
    text = (text.replace('fill-opacity="context-fill-opacity"', "")
            .replace("context-fill", QColor(color).name()))
    data = QByteArray(text.encode("utf-8"))
    side = int(round(size * ratio))
    image = None
    renderer = QSvgRenderer(data) if QSvgRenderer is not None else None
    if renderer is not None and renderer.isValid():
        image = QImage(side, side, QImage.Format.Format_ARGB32_Premultiplied)
        image.fill(Qt.GlobalColor.transparent)
        p = QPainter(image)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        renderer.render(p, QRectF(0, 0, side, side))
        p.end()
    else:
        image = QImage.fromData(data, "SVG")
        if image.isNull():
            return None
        image = image.scaled(QSize(side, side),
                             Qt.AspectRatioMode.KeepAspectRatio,
                             Qt.TransformationMode.SmoothTransformation)
    pix = QPixmap.fromImage(image)
    pix.setDevicePixelRatio(ratio)
    return pix
