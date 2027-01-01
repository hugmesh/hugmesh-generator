"""The offline wiki reader's box on the Domain services step. Every rule and text is core/wiki_offline.py's."""
from __future__ import annotations

import datetime as _dt

from ..qt import QtWidgets, Signal
from ...core import wiki_offline
from ..styles import muted

BOX_TITLE = "Offline wiki reader (the whole mesh)"


def local_hour_text(hour_utc: int, now: _dt.datetime | None = None) -> str:
    """``03:00 UTC is 19:00 on this computer`` (today's offset, so a clock change is honest)."""
    now = now or _dt.datetime.now(_dt.timezone.utc)
    slot = now.astimezone(_dt.timezone.utc).replace(hour=wiki_offline.clean_hour(hour_utc), minute=0, second=0,
                                                    microsecond=0)
    local = slot.astimezone()
    return f"{slot:%H:%M} UTC is {local:%H:%M} on this computer"


class WikiOfflineBox(QtWidgets.QGroupBox):
    """A check box, on by default, and the mesh's default schedule and size cap under it (#1607 item 4). Shown for a
    Docker mesh only: an image build has no such setting yet."""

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
        lay.addWidget(self.check)

        self.settings_box = QtWidgets.QWidget()
        self.settings_box.setObjectName("wiki_offline_settings")
        form = QtWidgets.QFormLayout(self.settings_box)
        form.setContentsMargins(24, 0, 0, 0)
        # Spin boxes at their own size: a number box stretched across a wide window reads as a text field.
        form.setFieldGrowthPolicy(QtWidgets.QFormLayout.FieldGrowthPolicy.FieldsStayAtSizeHint)
        self.hour = QtWidgets.QSpinBox()
        self.hour.setObjectName("wiki_offline_hour")
        self.hour.setRange(*wiki_offline.HOUR_RANGE)
        self.hour.setValue(wiki_offline.DEFAULT_HOUR_UTC)
        self.hour.setSuffix(":00 UTC")
        self.hour.setAccessibleName(wiki_offline.HOUR_LABEL + " (UTC hour)")
        form.addRow(wiki_offline.HOUR_LABEL + ":", self.hour)
        # on a row of its own, wrapped: beside the hour it set the page's minimum width on a small window
        self.hour_local = QtWidgets.QLabel()
        self.hour_local.setObjectName("wiki_offline_hour_local")
        self.hour_local.setWordWrap(True)
        self.hour_local.setStyleSheet(muted())
        form.addRow(self.hour_local)
        self.keep = QtWidgets.QSpinBox()
        self.keep.setObjectName("wiki_offline_keep")
        self.keep.setRange(*wiki_offline.KEEP_RANGE)
        self.keep.setValue(wiki_offline.DEFAULT_KEEP)
        self.keep.setAccessibleName(wiki_offline.KEEP_LABEL)
        form.addRow(wiki_offline.KEEP_LABEL + ":", self.keep)
        self.schedule_help = QtWidgets.QLabel(wiki_offline.SCHEDULE_HOW)
        self.schedule_help.setObjectName("wiki_offline_schedule_help")
        self.schedule_help.setWordWrap(True)
        self.schedule_help.setStyleSheet(muted())
        form.addRow(self.schedule_help)
        self.cap = QtWidgets.QSpinBox()
        self.cap.setObjectName("wiki_offline_cap")
        self.cap.setRange(*wiki_offline.CAP_RANGE)
        self.cap.setValue(wiki_offline.DEFAULT_CAP_GB)
        self.cap.setSuffix(" GiB")
        self.cap.setSpecialValueText("no cap")
        self.cap.setAccessibleName(wiki_offline.CAP_LABEL + " (GiB, 0 for no cap)")
        form.addRow(wiki_offline.CAP_LABEL + ":", self.cap)
        self.cap_help = QtWidgets.QLabel(wiki_offline.CAP_HOW)
        self.cap_help.setObjectName("wiki_offline_cap_help")
        self.cap_help.setWordWrap(True)
        self.cap_help.setStyleSheet(muted())
        form.addRow(self.cap_help)
        lay.addWidget(self.settings_box)
        # one width for the three number boxes, so they line up: the widest one's own size
        width = max(w.sizeHint().width() for w in (self.hour, self.keep, self.cap))
        for w in (self.hour, self.keep, self.cap):
            w.setMinimumWidth(width)

        self._show_local()
        self.check.toggled.connect(self._toggled)
        self.hour.valueChanged.connect(lambda _v: (self._show_local(), self.changed.emit()))
        self.keep.valueChanged.connect(lambda _v: self.changed.emit())
        self.cap.valueChanged.connect(lambda _v: self.changed.emit())

    def _show_local(self) -> None:
        self.hour_local.setText(local_hour_text(self.hour.value()))

    def _toggled(self, on: bool) -> None:
        self.settings_box.setEnabled(on)
        self.changed.emit()

    def value(self) -> bool:
        return self.check.isChecked()

    def set_value(self, on: bool) -> None:
        self.check.setChecked(on is not False)
        self.settings_box.setEnabled(self.check.isChecked())

    def settings(self) -> dict:
        """The three mesh settings, in the record's field names."""
        return {"wiki_offline_hour": self.hour.value(), "wiki_offline_keep": self.keep.value(),
                "wiki_offline_cap_gb": self.cap.value()}

    def set_settings(self, hour, keep, cap_gb) -> None:
        self.hour.setValue(wiki_offline.clean_hour(hour))
        self.keep.setValue(wiki_offline.clean_keep(keep))
        self.cap.setValue(wiki_offline.clean_cap_gb(cap_gb))
