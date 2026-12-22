"""Shared building blocks for a tidier, livelier Studio that still follows the system theme.

Nothing here hard-codes a surface or text colour: cards, borders and accents are derived at
paint time from the widget's own QPalette, so a light theme, a dark theme and a high-contrast
theme all stay right, and a theme switch repaints correctly. The only fixed numbers are
geometry (radius, spacing) and the blend ratios.

* :class:`Card`        a rounded, slightly raised surface (optionally hoverable).
* :class:`PageHeader`  an icon/Mochi + title + one-line summary strip with an accent bar.
* :class:`Disclosure`  a titled section, CLOSED by default: where advanced options go.
* :func:`accent`, :func:`blend`, :func:`muted_color`  palette-derived colours.
* :data:`SPACE`        the one spacing scale.
"""
from __future__ import annotations

from . import choice_icons
from .qt import Qt, QtCore, QtGui, QtWidgets

SPACE = {"xs": 4, "s": 8, "m": 12, "l": 18, "xl": 26}
RADIUS = 10


def blend(a: QtGui.QColor, b: QtGui.QColor, t: float) -> QtGui.QColor:
    """*a* moved *t* (0..1) of the way to *b*."""
    t = max(0.0, min(1.0, t))
    return QtGui.QColor(
        round(a.red() + (b.red() - a.red()) * t),
        round(a.green() + (b.green() - a.green()) * t),
        round(a.blue() + (b.blue() - a.blue()) * t))


def accent(pal: QtGui.QPalette) -> QtGui.QColor:
    return pal.color(QtGui.QPalette.ColorRole.Highlight)


def muted_color(pal: QtGui.QPalette, fills=()) -> QtGui.QColor:
    """Secondary text: the window text pulled toward the window by at most 38%, less where that
    would drop below 4.5:1 (the WCAG floor) on the window or on any of *fills*, the surfaces
    the text is painted on. The Active colours are used whatever state the widget is in, so a
    colour derived while it is disabled is still right once it is enabled. A theme whose own
    text misses the floor gets that text unchanged."""
    group = QtGui.QPalette.ColorGroup.Active
    text = pal.color(group, QtGui.QPalette.ColorRole.WindowText)
    window = pal.color(group, QtGui.QPalette.ColorRole.Window)
    for percent in range(38, 0, -2):
        c = blend(text, window, percent / 100)
        if all(choice_icons._contrast(c, f) >= 4.5 for f in (window, *fills)):  # noqa: SLF001 - shared guard
            return c
    return text


def link_color(pal: QtGui.QPalette) -> QtGui.QColor:
    """A readable hyperlink colour on this palette: the accent pulled toward the text colour,
    so it is a clear step lighter on a dark theme and darker on a light one (the stock Link
    role is dark blue either way and vanishes on a dark card)."""
    return blend(accent(pal), pal.color(QtGui.QPalette.ColorRole.WindowText), 0.35)


def is_dark(pal: QtGui.QPalette) -> bool:
    return pal.color(QtGui.QPalette.ColorRole.Window).lightness() < 128


def card_colors(pal: QtGui.QPalette, hover: bool = False) -> tuple[QtGui.QColor, QtGui.QColor]:
    """(fill, border) for a card on *pal*: raised from the window toward the base colour, with a
    border that picks up the accent when hovered."""
    window = pal.color(QtGui.QPalette.ColorRole.Window)
    base = pal.color(QtGui.QPalette.ColorRole.Base)
    fill = blend(window, base, 0.65)
    border = blend(window, pal.color(QtGui.QPalette.ColorRole.WindowText), 0.16)
    if hover:
        border = blend(border, accent(pal), 0.85)
        fill = blend(fill, accent(pal), 0.06)
    return fill, border


class Card(QtWidgets.QFrame):
    """A rounded raised surface. Put a layout on it like any QFrame; that layout's margins are
    the card's padding (contents margins on the frame would be added on top of them)."""

    def __init__(self, parent=None, *, hoverable: bool = False):
        super().__init__(parent)
        self._hoverable = hoverable
        self._hover = False
        self.setAttribute(Qt.WidgetAttribute.WA_Hover, hoverable)

    def enterEvent(self, e):  # noqa: N802 - Qt override
        if self._hoverable:
            self._hover = True; self.update()
        super().enterEvent(e)

    def leaveEvent(self, e):  # noqa: N802 - Qt override
        if self._hoverable:
            self._hover = False; self.update()
        super().leaveEvent(e)

    def paintEvent(self, event):  # noqa: N802 - Qt override
        fill, border = card_colors(self.palette(), self._hover)
        p = QtGui.QPainter(self)
        p.setRenderHint(QtGui.QPainter.RenderHint.Antialiasing)
        r = QtCore.QRectF(self.rect()).adjusted(0.5, 0.5, -0.5, -0.5)
        p.setBrush(fill)
        p.setPen(QtGui.QPen(border, 1))
        p.drawRoundedRect(r, RADIUS, RADIUS)
        p.end()
        super().paintEvent(event)


class PageHeader(Card):
    """[icon] Title / one-line summary, with a thin accent bar down the left edge."""

    def __init__(self, title: str, summary: str = "", icon: QtGui.QPixmap | None = None, parent=None):
        super().__init__(parent)
        row = QtWidgets.QHBoxLayout(self)
        row.setContentsMargins(SPACE["l"], SPACE["m"], SPACE["m"], SPACE["m"])
        row.setSpacing(SPACE["m"])
        self.icon = QtWidgets.QLabel()
        if icon is not None:
            self.icon.setPixmap(icon)
            row.addWidget(self.icon, 0, Qt.AlignmentFlag.AlignVCenter)
        col = QtWidgets.QVBoxLayout()
        col.setSpacing(SPACE["xs"])
        self.title = QtWidgets.QLabel(title)
        f = self.title.font(); f.setPointSizeF(f.pointSizeF() * 1.35); f.setBold(True)
        self.title.setFont(f)
        self.summary = QtWidgets.QLabel(summary)
        self.summary.setWordWrap(True)
        pal = self.summary.palette()
        pal.setColor(QtGui.QPalette.ColorRole.WindowText, muted_color(pal))
        self.summary.setPalette(pal)
        self.summary.setVisible(bool(summary))
        col.addWidget(self.title)
        col.addWidget(self.summary)
        row.addLayout(col, 1)

    def paintEvent(self, event):  # noqa: N802 - Qt override
        super().paintEvent(event)
        p = QtGui.QPainter(self)
        p.setRenderHint(QtGui.QPainter.RenderHint.Antialiasing)
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(accent(self.palette()))
        p.drawRoundedRect(QtCore.QRectF(1, RADIUS, 4, self.height() - 2 * RADIUS), 2, 2)
        p.end()


class Disclosure(QtWidgets.QWidget):
    """A titled section that starts CLOSED; the home of 'Show advanced' options."""

    toggled = QtCore.Signal(bool) if hasattr(QtCore, "Signal") else QtCore.pyqtSignal(bool)

    def __init__(self, title: str, parent=None, *, open_: bool = False):
        super().__init__(parent)
        self._title = title
        lay = QtWidgets.QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.setSpacing(SPACE["xs"])
        self.button = QtWidgets.QToolButton()
        self.button.setCheckable(True)
        self.button.setToolButtonStyle(Qt.ToolButtonStyle.ToolButtonTextBesideIcon)
        self.button.setAutoRaise(True)
        self.button.toggled.connect(self._on_toggled)
        self.body = QtWidgets.QWidget()
        self.body_layout = QtWidgets.QVBoxLayout(self.body)
        self.body_layout.setContentsMargins(SPACE["l"], 0, 0, 0)
        lay.addWidget(self.button, 0, Qt.AlignmentFlag.AlignLeft)
        lay.addWidget(self.body)
        self.button.setChecked(open_)
        self._on_toggled(open_)

    def _on_toggled(self, on: bool) -> None:
        self.button.setArrowType(Qt.ArrowType.DownArrow if on else Qt.ArrowType.RightArrow)
        self.button.setText(self._title)
        self.body.setVisible(on)
        self.toggled.emit(on)

    def is_open(self) -> bool:
        return self.button.isChecked()

    def set_open(self, on: bool) -> None:
        self.button.setChecked(on)
