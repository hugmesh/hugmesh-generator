"""The Discord bridge's box on the Domain services step. Every rule and text is core/discord_bridge.py's."""
from __future__ import annotations

from ..qt import QtWidgets, Signal
from ...core import discord_bridge
from ..styles import muted
from ._widgets import _file_picker

BOX_TITLE = "Discord bridge (the whole mesh)"


class DiscordBridgeBox(QtWidgets.QGroupBox):
    """``lane`` is "docker" (the token file's path) or "image" (only says where the token goes)."""

    changed = Signal()

    def __init__(self, lane: str = "docker", parent=None) -> None:
        super().__init__(BOX_TITLE, parent)
        self.setObjectName("discord_bridge_box")
        self.lane = lane
        lay = QtWidgets.QVBoxLayout(self)
        self.help = QtWidgets.QLabel(discord_bridge.HOW if lane == "docker" else discord_bridge.IMAGE_NOTE)
        self.help.setObjectName("discord_bridge_help")
        self.help.setWordWrap(True)
        self.help.setStyleSheet(muted())
        lay.addWidget(self.help)
        self.token_file = None
        if lane != "docker":
            return
        row = QtWidgets.QHBoxLayout()
        self.token_file = QtWidgets.QLineEdit()
        self.token_file.setObjectName("discord_bridge_token_file")
        self.token_file.setAccessibleName("Discord bot token file")
        self.token_file.setPlaceholderText("full path of the file that holds the bot token")
        self.token_file.textChanged.connect(self._edited)
        label = QtWidgets.QLabel("Bot token file:")
        label.setBuddy(self.token_file)
        self.browse = _file_picker(self, self.token_file, "Discord bot token file")
        self.browse.setObjectName("discord_bridge_token_browse")
        self.browse.setAccessibleName("Choose the Discord bot token file")
        for w in (label, self.token_file, self.browse):
            row.addWidget(w)
        lay.addLayout(row)
        self.state = QtWidgets.QLabel("")
        self.state.setObjectName("discord_bridge_state")
        self.state.setWordWrap(True)
        lay.addWidget(self.state)
        self._edited()

    def value(self) -> str:
        return self.token_file.text().strip() if self.token_file is not None else ""

    def set_value(self, path: str) -> None:
        if self.token_file is not None:
            self.token_file.setText(path or "")

    def _edited(self, _text: str = "") -> None:
        # Matrix is chosen on other tabs of this step; the plan says when it is missing
        why = discord_bridge.problems(self.value(), social=True)
        self.state.setText("Not usable yet: " + why[0] + "." if why
                           else "On: it starts with the mesh." if self.value() else "Off.")
        self.changed.emit()
