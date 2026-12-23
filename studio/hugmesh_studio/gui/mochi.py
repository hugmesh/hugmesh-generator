"""Mochi, the HugMesh mascot, as a Qt image (CC BY 4.0, (c) HugMesh contributors).

One place draws her: the welcome hero, About, empty states, and (later) the AI-help badge,
notifications and the tray pop-up. The SVG is animated in the docs site; QtSvg renders a
still, which is what every surface here wants. Pixmaps are cached per (size, ratio).

If QtSvg is missing (a trimmed Qt install) :func:`mochi_pixmap` paints a small lilac disc
with an "M" instead, so no caller ever has to handle her absence.
"""
from __future__ import annotations

import os

from .qt import BINDING, Qt, QtCore, QtGui, QtWidgets

CREDIT = "Mochi, (c) HugMesh contributors, CC BY 4.0"
CREDIT_HTML = ('Mochi the mascot, &copy; HugMesh contributors, '
               '<a href="https://creativecommons.org/licenses/by/4.0/">CC BY 4.0</a>')
ASSET = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                     "assets", "mochi", "mochi.svg")

# Only from the binding qt.py chose: a PyQt6 renderer cannot draw on a PySide6 painter, so
# borrowing the other binding's QtSvg raises TypeError. Missing here means the placeholder.
try:  # pragma: no cover - which one imports is environment dependent
    if BINDING == "PySide6":
        from PySide6 import QtSvg  # type: ignore
    else:
        from PyQt6 import QtSvg  # type: ignore
except ImportError:  # pragma: no cover
    QtSvg = None

_cache: dict[tuple[int, int], QtGui.QPixmap] = {}


def available() -> bool:
    """True when the real artwork can be drawn (QtSvg present and the file valid)."""
    if QtSvg is None or not os.path.isfile(ASSET):
        return False
    return QtSvg.QSvgRenderer(ASSET).isValid()


def _placeholder(px: int) -> QtGui.QPixmap:
    pm = QtGui.QPixmap(px, px)
    pm.fill(Qt.GlobalColor.transparent)
    p = QtGui.QPainter(pm)
    p.setRenderHint(QtGui.QPainter.RenderHint.Antialiasing)
    p.setBrush(QtGui.QColor("#a48be0"))
    p.setPen(Qt.PenStyle.NoPen)
    p.drawEllipse(1, 1, px - 2, px - 2)
    p.setPen(QtGui.QColor("white"))
    f = p.font(); f.setBold(True); f.setPixelSize(max(8, px // 2)); p.setFont(f)
    p.drawText(pm.rect(), Qt.AlignmentFlag.AlignCenter, "M")
    p.end()
    return pm


def mochi_pixmap(px: int = 96, ratio: float = 1.0) -> QtGui.QPixmap:
    """Mochi at *px* logical pixels (square), sharp at device pixel ratio *ratio*."""
    key = (int(px), int(round(ratio * 100)))
    hit = _cache.get(key)
    if hit is not None:
        return QtGui.QPixmap(hit)
    side = max(1, int(px * ratio))
    if QtSvg is None or not os.path.isfile(ASSET):
        pm = _placeholder(side)
    else:
        r = QtSvg.QSvgRenderer(ASSET)
        if not r.isValid():
            pm = _placeholder(side)
        else:
            pm = QtGui.QPixmap(side, side)
            pm.fill(Qt.GlobalColor.transparent)
            p = QtGui.QPainter(pm)
            p.setRenderHint(QtGui.QPainter.RenderHint.Antialiasing)
            r.render(p, QtCore.QRectF(0, 0, side, side))
            p.end()
    pm.setDevicePixelRatio(ratio)
    _cache[key] = pm
    return QtGui.QPixmap(pm)


def mochi_icon(sizes=(16, 24, 32, 48, 64, 128)) -> QtGui.QIcon:
    ic = QtGui.QIcon()
    for s in sizes:
        ic.addPixmap(mochi_pixmap(s))
    return ic


class MochiLabel(QtWidgets.QLabel):
    """A QLabel showing Mochi at a fixed logical size, re-rendered for the screen's ratio."""

    def __init__(self, px: int = 96, parent=None):
        super().__init__(parent)
        self._px = px
        self.setFixedSize(px, px)
        self.setAccessibleName("Mochi, the HugMesh mascot")
        self.setPixmap(mochi_pixmap(px, 1.0))

    def showEvent(self, event):  # noqa: N802 - Qt override
        ratio = self.devicePixelRatioF()
        self.setPixmap(mochi_pixmap(self._px, ratio if ratio >= 1.0 else 1.0))
        super().showEvent(event)
