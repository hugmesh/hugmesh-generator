"""The "App settings" group on the Domain services page: for the apps THIS domain provides, the
settings each app declares editable (core/app_attributes.py), with the default and a note when
a value differs. Qt widgets only; every rule (types, limits, secret references) is the core's.

A secret setting takes the NAME of a Vault/Kubernetes secret, never the secret (issue #1319);
it is a plain-text field whose label says so, and its value is a name, so it is safe to show.
"""
from __future__ import annotations

from ..qt import QtWidgets, Signal
from ...core import app_attributes
from ..styles import muted


class AppSettingsBox(QtWidgets.QGroupBox):
    """Rebuilt for one domain by :meth:`show_for`; :attr:`changed` fires after any edit that
    the core accepted. :meth:`values` is the stored form (only non-default values)."""

    changed = Signal()

    def __init__(self, parent=None) -> None:
        super().__init__("App settings", parent)
        self.setAccessibleName("App settings for this domain")
        self._grid = QtWidgets.QGridLayout(self)
        self._values: dict[str, dict] = {}
        self._editors: dict[tuple[str, str], QtWidgets.QWidget] = {}
        self._loading = False
        self._domain = ""
        self.note = QtWidgets.QLabel("")
        self.note.setWordWrap(True)
        self.note.setStyleSheet(muted())
        self.setVisible(False)

    # ---- model ---------------------------------------------------------------------------
    def values(self) -> dict[str, dict]:
        return app_attributes.clean(self._values)

    def _say(self, text: str, ok: bool = True) -> None:
        self.note.setStyleSheet(muted() if ok else "color: #a05000;")
        self.note.setText(text)

    def _set(self, app: str, row: dict, value) -> None:
        if self._loading:
            return
        why = app_attributes.problems(app, {row["key"]: value}, self._domain)
        if why:
            self._say(why[0], False)
            return
        bucket = self._values.setdefault(app, {})
        if value == row.get("default"):
            bucket.pop(row["key"], None)
        else:
            bucket[row["key"]] = value
        self._say("")
        self.changed.emit()

    # ---- view ----------------------------------------------------------------------------
    def show_for(self, apps: list[str], values: dict[str, dict], domain: str = "") -> None:
        """Rebuild for the apps the domain provides (catalogue order) with its stored values."""
        self._loading = True
        self._domain = domain
        try:
            while self._grid.count():
                w = self._grid.takeAt(0).widget()
                if w is not None and w is not self.note:
                    w.deleteLater()
            self._editors = {}
            self._values = {a: dict(v) for a, v in (values or {}).items()}
            r = 0
            shown = [a for a in apps if a in app_attributes.SCHEMAS]
            for app in shown:
                sc = app_attributes.SCHEMAS[app]
                head = QtWidgets.QLabel(f"<b>{app}</b>")
                self._grid.addWidget(head, r, 0, 1, 3)
                r += 1
                rows = sc["attributes"]
                if not rows:
                    lab = QtWidgets.QLabel(sc["note"])
                    lab.setWordWrap(True)
                    lab.setStyleSheet(muted())
                    self._grid.addWidget(lab, r, 0, 1, 3)
                    r += 1
                for row in rows:
                    r = self._add_row(r, app, row)
            self._grid.addWidget(self.note, r, 0, 1, 3)
            self.setVisible(bool(shown))
        finally:
            self._loading = False

    def _add_row(self, r: int, app: str, row: dict) -> int:
        cur = self._values.get(app, {}).get(row["key"], row.get("default"))
        label = row["label"] + (" (a secret's NAME)" if row["type"] == "secretref" else "")
        lab = QtWidgets.QLabel(label + ":")
        t = row["type"]
        if t == "bool":
            ed = QtWidgets.QCheckBox()
            ed.setChecked(bool(cur))
            ed.toggled.connect(lambda v, a=app, rw=row: self._set(a, rw, bool(v)))
        elif t == "int":
            ed = QtWidgets.QSpinBox()
            ed.setRange(row.get("min", 0), row.get("max", 2 ** 31 - 1))
            ed.setValue(int(cur or 0))
            ed.valueChanged.connect(lambda v, a=app, rw=row: self._set(a, rw, int(v)))
        elif t == "enum":
            ed = QtWidgets.QComboBox()
            ed.addItems(list(row["choices"]))
            ed.setCurrentText(str(cur))
            ed.currentTextChanged.connect(lambda v, a=app, rw=row: self._set(a, rw, str(v)))
        else:
            ed = QtWidgets.QLineEdit(str(cur or ""))
            ed.editingFinished.connect(lambda a=app, rw=row, e=ed: self._set(a, rw, e.text().strip()))
        ed.setAccessibleName(f"{app} {row['label']}")
        ed.setToolTip(row["help"] + f"  Default: {row.get('default')!r}."
                      + ("  Applies after a rollout." if row["restart"] == "rollout" else ""))
        lab.setBuddy(ed)
        self._editors[(app, row["key"])] = ed
        self._grid.addWidget(lab, r, 0)
        self._grid.addWidget(ed, r, 1, 1, 2)
        return r + 1
