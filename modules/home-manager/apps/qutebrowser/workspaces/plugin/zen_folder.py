# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at http://mozilla.org/MPL/2.0/.
#
# Zen Browser's folder icon, drawn with QPainter: its paths and the way it
# opens come from Zen (https://github.com/zen-browser/desktop,
# src/zen/folders/ZenFolder.mjs and zen-folder-icon.inc.css, MPL 2.0).

"""Zen's folder icon: the back folder, the front one and three dots, on
Zen's 27 x 27 box; open, the two halves skew apart as Zen's do."""

import math

from qutebrowser.qt.core import QPointF, QRectF, Qt
from qutebrowser.qt.gui import QBrush, QColor, QLinearGradient, QPainter, \
    QPainterPath, QPen


def _color(rgb):
    return QColor(*[int(v) for v in rgb])


def _back():
    path = QPainterPath()
    path.moveTo(8, 5.625)
    path.lineTo(11.9473, 5.625)
    path.cubicTo(12.4866, 5.625, 13.0105, 5.80861, 13.4316, 6.14551)
    path.lineTo(14.2881, 6.83105)
    path.cubicTo(14.9308, 7.34508, 15.7298, 7.625, 16.5527, 7.625)
    path.lineTo(20, 7.625)
    path.cubicTo(21.3117, 7.625, 22.375, 8.68832, 22.375, 10)
    path.lineTo(22.375, 20)
    path.cubicTo(22.375, 21.3117, 21.3117, 22.375, 20, 22.375)
    path.lineTo(8, 22.375)
    path.cubicTo(6.68832, 22.375, 5.625, 21.3117, 5.625, 20)
    path.lineTo(5.625, 8)
    path.cubicTo(5.625, 6.68832, 6.68832, 5.625, 8, 5.625)
    path.closeSubpath()
    return path


def draw(painter, rect, colors, opened, dots, emoji="", font=None):
    """The folder in rect (28 x 28) with colors {"back", "front", "stroke"}
    (rgb), closed or open; dots: it is closed over the selected tab; emoji:
    the folder's own icon, on its front."""
    painter.save()
    painter.setRenderHint(QPainter.RenderHint.Antialiasing)
    painter.translate(rect.x() - 1, rect.y() - 1)
    painter.scale(rect.width() / 27, rect.height() / 27)
    stroke = QPen(_color(colors["stroke"]), 1.5)
    stroke.setJoinStyle(Qt.PenJoinStyle.RoundJoin)

    def shaded(path, top, bottom):
        grad = QLinearGradient(14, top, 14, bottom)
        grad.setColorAt(0, QColor(255, 255, 255, 26))
        grad.setColorAt(1, QColor(0, 0, 0, 26))
        painter.fillPath(path, QBrush(grad))
        painter.strokePath(path, stroke)

    painter.save()
    if opened:
        painter.shear(math.tan(math.radians(16)), 0)
        painter.translate(-4, 2)
        painter.scale(0.85, 0.85)
    back = _back()
    painter.fillPath(back, _color(colors["back"]))
    shaded(back, 5.625, 22.375)
    painter.restore()
    painter.save()
    if opened:
        painter.shear(math.tan(math.radians(-16)), 0)
        painter.translate(8, 2)
        painter.scale(0.85, 0.85)
    front = QPainterPath()
    front.addRoundedRect(QRectF(5.625, 9.625, 16.75, 12.75), 2.375, 2.375)
    painter.fillPath(front, _color(colors["front"]))
    shaded(front, 9.625, 22.375)
    if dots:
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(_color(colors["stroke"]))
        for cx in (10, 14, 18):
            painter.drawEllipse(QPointF(cx, 16), 1.25, 1.25)
    elif emoji:
        if font is not None:
            painter.setFont(font)
        painter.drawText(QRectF(8.5, 10.5, 11, 11), Qt.AlignmentFlag.AlignCenter,
                         emoji)
    painter.restore()
    painter.restore()
