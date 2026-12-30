"""The offline wiki reader's box on the Domain services step. Every rule and text is core/wiki_offline.py's."""
from __future__ import annotations

from ..qt import QtWidgets, Signal
from ...core import wiki_offline
from ..styles import muted

BOX_TITLE = "Offline wiki reader (the whole mesh)"


class WikiOfflineBox(QtWidgets.QGroupBox):
    """One check box, on by default. Shown for a Docker mesh only: an image build has no such setting yet."""

    changed = Signal()

    def __init__(self, parent=None) -> None:
        super().__init__(BOX_TITLE, parent)
        self.setObjectName("wiki_offline_box")
        lay = QtWidgets.QVBoxLayout(self)
        self.help = QtWidgets.QLabel(wiki_offline.HOW)
        self.help.setObjectName("wiki_offline_help")
        self.help.setWordWrap(True)
        self.help.setStyleSheet(muted())
        lay.addWidget(self.help)
        self.check = QtWidgets.QCheckBox(wiki_offline.LABEL)
        self.check.setObjectName("wiki_offline_check")
        self.check.setAccessibleName(wiki_offline.LABEL)
        self.check.setChecked(True)
        self.check.toggled.connect(lambda _on: self.changed.emit())
        lay.addWidget(self.check)

    def value(self) -> bool:
        return self.check.isChecked()

    def set_value(self, on: bool) -> None:
        self.check.setChecked(on is not False)
