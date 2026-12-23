"""The HugMesh brand mark: Mochi, the HugMesh dragon (CC BY 4.0, see assets/MOCHI-LICENSE.txt).

One canonical Studio icon. Every top-level window, the QApplication, the tray and (through
packaging/gen_icons.py) the executable's .ico/.icns, the Flatpak icon and the installer's
icon are all drawn from :func:`brand_pixmap`, so they cannot drift apart. The artwork is the
512px still ``assets/mochi.png`` that the docs site uses; if that file is somehow missing the
old navy rounded square with a white 'S' is painted instead, so the app still has an icon.

Qt-only by design: importing this pulls in nothing but the binding shim, so app.py
and the tray both reuse it without dragging in the wider GUI. tray.py adds its
build-state badge overlay on top of :func:`brand_pixmap`.
"""
from __future__ import annotations

import os

from .qt import Qt, QtGui

ICON_PX = 64

_ASSETS = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "assets")
#: Mochi's whole figure, and just the head: the whole dragon turns to mush at tray and
#: favicon sizes, so up to ``FACE_MAX_PX`` the head fills the square instead (512 x 512 each).
MOCHI_PNG = os.path.join(_ASSETS, "mochi.png")
MOCHI_FACE_PNG = os.path.join(_ASSETS, "mochi-face.png")
FACE_MAX_PX = 64


def brand_pixmap(size: int = ICON_PX) -> QtGui.QPixmap:
    """A fresh square pixmap of Mochi, ``size`` px a side (default the tray size). Returned
    fresh each call so a badge painter can mutate it without touching a shared pixmap.
    Asking for a bigger ``size`` (the icon generator asks for 512) re-reads the 512px
    artwork rather than upscaling a small copy."""
    art = QtGui.QPixmap(MOCHI_FACE_PNG if size <= FACE_MAX_PX else MOCHI_PNG)
    if not art.isNull():
        return art.scaled(size, size, Qt.AspectRatioMode.KeepAspectRatio,
                          Qt.TransformationMode.SmoothTransformation)
    return _fallback_pixmap(size)


def _fallback_pixmap(size: int = ICON_PX) -> QtGui.QPixmap:
    """The pre-Mochi mark (navy rounded square, white 'S'), used only if the artwork file is missing."""
    pm = QtGui.QPixmap(ICON_PX, ICON_PX)
    pm.fill(Qt.GlobalColor.transparent)
    p = QtGui.QPainter(pm)
    p.setRenderHint(QtGui.QPainter.RenderHint.Antialiasing)
    p.setBrush(QtGui.QColor("#1f2740"))
    p.setPen(QtGui.QColor("#3f5b8c"))
    p.drawRoundedRect(4, 4, 56, 56, 12, 12)
    p.setPen(QtGui.QColor("white"))
    f = p.font(); f.setBold(True); f.setPointSize(30); p.setFont(f)
    p.drawText(pm.rect(), Qt.AlignmentFlag.AlignCenter, "S")
    p.end()
    return pm if size == ICON_PX else pm.scaled(size, size, Qt.AspectRatioMode.KeepAspectRatio,
                                               Qt.TransformationMode.SmoothTransformation)


def brand_icon() -> QtGui.QIcon:
    """The plain brand icon (no build badge)."""
    return QtGui.QIcon(brand_pixmap())
