"""The lane bar of the Studio's Mesh panel (#1571 phase 2): one card per lane.

Docker compose, Kubernetes (kind) and Emulated devices each get a card with the lane's
state in one line ("Running · 38/40 ready"), its own buttons and, where a button may
not run, the reason in its tooltip. What a card says is decided by
:mod:`..core.mesh_lanes`; this file only draws it.

THE BUTTONS ARE MOVED, NOT COPIED. The local-mesh page's own Start a mesh…, Stop mesh,
Open web UI, Start DevOps lane and Delete DevOps lane buttons, and the running-mesh
monitor's Halt and Resume, are re-parented into the cards (:meth:`LaneCardsBar.adopt`).
Their handlers, gates and tooltips stay where they were, so every rule those buttons
already carried (busy guard, native Windows refusals, the halt tri-state) holds on the
card. The only new buttons are each lane's Restart, whose state this bar sets from the
card model, and whose press the page handles (``restart_requested``).

No modal dialogs and no work on the window thread: a press only emits.
"""
from __future__ import annotations

from ...core import mesh_lanes
from ..flow_layout import flow_box
from ..qt import Qt, QtWidgets, Signal
from .progress import _STATUS_GLYPH

__all__ = ["LaneCard", "LaneCardsBar"]


def _glyph(state: str) -> tuple[str, str]:
    return _STATUS_GLYPH.get(state, _STATUS_GLYPH["queued"])


class LaneCard(QtWidgets.QFrame):
    """One lane's card: title, one status line, a wrapping row of buttons, a note."""

    def __init__(self, lane: str, parent=None):
        super().__init__(parent)
        self.lane = lane
        self.setObjectName(f"laneCard_{lane}")
        self.setFrameShape(QtWidgets.QFrame.Shape.StyledPanel)
        self.setSizePolicy(QtWidgets.QSizePolicy.Policy.Expanding,
                           QtWidgets.QSizePolicy.Policy.Maximum)
        lay = QtWidgets.QVBoxLayout(self)
        lay.setContentsMargins(8, 6, 8, 8)
        lay.setSpacing(4)
        self.title = QtWidgets.QLabel(mesh_lanes.TITLES.get(lane, lane))
        self.title.setStyleSheet("font-weight: bold;")
        lay.addWidget(self.title)
        self.status = QtWidgets.QLabel("")
        self.status.setObjectName(f"laneStatus_{lane}")
        self.status.setTextFormat(Qt.TextFormat.PlainText)
        lay.addWidget(self.status)
        self.buttons_box, self.buttons = flow_box("")
        lay.addWidget(self.buttons_box)
        self.note = QtWidgets.QLabel("")
        self.note.setWordWrap(True)
        self.note.setTextFormat(Qt.TextFormat.PlainText)
        self.note.setStyleSheet("color: gray;")
        self.note.setVisible(False)
        lay.addWidget(self.note)
        self.card: mesh_lanes.LaneCard | None = None

    def add_button(self, btn: QtWidgets.QAbstractButton) -> None:
        """Put ``btn`` on this card (re-parents it: a button lives in one place)."""
        self.buttons.addWidget(btn)
        btn.setVisible(True)

    def set_note(self, text: str) -> None:
        self.note.setText(text)
        self.note.setVisible(bool(text))

    def render(self, card: mesh_lanes.LaneCard) -> None:
        self.card = card
        glyph, colour = _glyph(card.state)
        self.status.setText(f"{glyph} {card.headline}")
        self.status.setStyleSheet(f"color: {colour};")
        self.status.setToolTip(card.detail)


class LaneCardsBar(QtWidgets.QWidget):
    """The three lane cards side by side, with each lane's Restart."""

    #: The lane whose Restart was pressed ("compose" or "kind").
    restart_requested = Signal(str)

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setObjectName("laneCardsBar")
        lay = QtWidgets.QHBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.setSpacing(8)
        self.cards: dict[str, LaneCard] = {}
        for lane in mesh_lanes.LANES:
            card = LaneCard(lane, self)
            self.cards[lane] = card
            lay.addWidget(card, 1, Qt.AlignmentFlag.AlignTop)
        self.restart_btns: dict[str, QtWidgets.QPushButton] = {}
        for lane, label in ((mesh_lanes.LANE_COMPOSE, "Restart all"),
                            (mesh_lanes.LANE_KIND, "Restart lane")):
            btn = QtWidgets.QPushButton(label)
            btn.setObjectName(f"laneRestart_{lane}")
            btn.clicked.connect(lambda _c=False, ln=lane: self.restart_requested.emit(ln))
            self.restart_btns[lane] = btn
        self.cards[mesh_lanes.LANE_DEVICES].set_note(mesh_lanes.DEVICES_NOTE)
        self.render(mesh_lanes.lane_cards(None, None))

    def adopt(self, lane: str, *buttons: QtWidgets.QAbstractButton,
              restart_after: int | None = None) -> None:
        """Move ``buttons`` onto ``lane``'s card, in order, with the lane's Restart
        placed after the ``restart_after``-th of them (at the end when None)."""
        card = self.cards[lane]
        restart = self.restart_btns.get(lane)
        for i, btn in enumerate(buttons):
            card.add_button(btn)
            if restart is not None and restart_after is not None and i + 1 == restart_after:
                card.add_button(restart)
        if restart is not None and restart.parentWidget() is not card.buttons_box:
            card.add_button(restart)

    def render(self, cards) -> None:
        """Draw ``cards`` (``mesh_lanes.lane_cards``) and arm each Restart from its
        card: enabled only when the card gives no refusal, with the refusal as the
        tooltip otherwise."""
        for card in cards:
            w = self.cards.get(card.lane)
            if w is None:
                continue
            w.render(card)
            btn = self.restart_btns.get(card.lane)
            if btn is None:
                continue
            why = card.restart_refusal
            btn.setEnabled(not why)
            tip = mesh_lanes.RESTART_TIPS.get(card.lane, "")
            btn.setToolTip(tip if not why else f"Not now: {why}.\n\n{tip}")
