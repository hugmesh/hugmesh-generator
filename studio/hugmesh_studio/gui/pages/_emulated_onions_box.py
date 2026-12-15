"""The mesh-emulation page's "Tor onions" box (#1179).

Pick a running emulated device, press Read, and see the onions its tor exported:
the mesh's own (primary) first, then one per domain, each with Copy and Open in Tor
Browser. The read is ``core.emulated_onions.read`` — one read-only ssh round trip on
the device's own channel — and runs off the GUI thread, because an ssh to a guest
that is still booting can take its whole timeout.

What the box never does: say "no onion" when the files were unreadable (it says
they were unreadable), or show an onion read from a device that has stopped or
restarted since as current (it says it is stale, and Open is greyed).
"""
from __future__ import annotations

import threading

from ..qt import Qt, QtCore, QtWidgets, Signal
from ..styles import MUTED, WARN
from ...core import emulated_onions, mesh_controls
from ._mesh_monitor_widget import (_ONION_COPY_TIP, _ONION_OPEN_TIP,
                                   _ElidedAddress, open_in_tor_browser)

_READ_TIP = ("Read this device's onion addresses over its own ssh login (read-only: "
             "it lists /var/lib/hugmesh/tor, using sudo -n only if the login cannot "
             "read it).")


class _ReadRelay(QtCore.QObject):
    """Carries a read's report from its thread to the GUI thread."""
    done = Signal(object)


class EmulatedOnionsBox(QtWidgets.QGroupBox):
    def __init__(self, parent=None, read_fn=None, open_fn=None):
        super().__init__("Tor onions of a running device", parent)
        self._read_fn = read_fn or emulated_onions.read
        self._open_fn = open_fn or open_in_tor_browser
        #: label -> the live registry record (docker lane), as of the page's last read
        self._devices: dict = {}
        #: label -> the last report read for it; kept across refreshes so a device
        #: that stops shows its old onions as STALE rather than losing them silently
        self._reports: dict[str, emulated_onions.OnionReport] = {}
        self._reading = ""
        self._refusal = ""
        #: label -> (open, copy) of the onion rows on screen
        self._rows: dict[str, tuple] = {}
        #: what the rows on screen were built from: a poll repaints every few
        #: seconds, and must not recreate buttons under the cursor
        self._shown = None
        self._relay = _ReadRelay(self)
        self._relay.done.connect(self._read_done)

        lay = QtWidgets.QVBoxLayout(self)
        top = QtWidgets.QHBoxLayout()
        top.addWidget(QtWidgets.QLabel("Device:"))
        self.device_combo = QtWidgets.QComboBox()
        self.device_combo.setMinimumWidth(180)
        self.device_combo.currentIndexChanged.connect(lambda *_: self._paint())
        top.addWidget(self.device_combo)
        self.read_btn = QtWidgets.QPushButton("Read onions")
        self.read_btn.setToolTip(_READ_TIP)
        self.read_btn.clicked.connect(self._read_clicked)
        top.addWidget(self.read_btn)
        top.addStretch(1)
        lay.addLayout(top)
        self.note = QtWidgets.QLabel()
        self.note.setWordWrap(True)
        self.note.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
        lay.addWidget(self.note)
        self.grid = QtWidgets.QGridLayout()
        self.grid.setColumnStretch(1, 1)
        lay.addLayout(self.grid)
        lay.addStretch(1)
        self._paint()

    # ── fed by the page ─────────────────────────────────────────────────────────
    def set_devices(self, devices, refusal: str = "") -> None:
        """The page's latest live records (``Device`` objects; None entries are
        skipped). ``refusal`` is why no device can be read on this backend."""
        self._refusal = refusal
        self._devices = {d.label: d for d in devices if d is not None}
        keep = self.selected_label()
        labels = sorted(set(self._devices) | set(self._reports))
        self.device_combo.blockSignals(True)
        self.device_combo.clear()
        self.device_combo.addItems(labels)
        if keep in labels:
            self.device_combo.setCurrentIndex(labels.index(keep))
        self.device_combo.blockSignals(False)
        self._paint()

    def selected_label(self) -> str:
        return self.device_combo.currentText()

    def onion_buttons(self, address: str):
        """``(open, copy)`` for that onion address, or None."""
        return self._rows.get(address)

    # ── the read ────────────────────────────────────────────────────────────────
    def _read_clicked(self) -> None:
        dev = self._devices.get(self.selected_label())
        if dev is None or self._reading:
            return
        self._reading = dev.label
        self._paint()
        relay, read = self._relay, self._read_fn

        def work():
            try:
                rep = read(dev)
            except Exception as exc:  # noqa: BLE001 — read() never raises; belt and braces
                rep = emulated_onions.OnionReport(dev.label, error=str(exc),
                                                  device_started_at=dev.started_at)
            relay.done.emit(rep)
        threading.Thread(target=work, name="onion-read", daemon=True).start()

    def _read_done(self, rep) -> None:
        self._reading = ""
        self._reports[rep.label] = rep
        self._paint()

    # ── painting ────────────────────────────────────────────────────────────────
    def _paint(self) -> None:
        label = self.selected_label()
        dev = self._devices.get(label)
        rep = self._reports.get(label)
        can_read = (not self._refusal and dev is not None and dev.is_running
                    and dev.ssh_host_port > 0 and bool(dev.ssh_key) and not self._reading)
        self.read_btn.setEnabled(can_read)
        self.read_btn.setText("Reading…" if self._reading else
                              ("Read again" if rep is not None else "Read onions"))
        stale = emulated_onions.stale_note(rep, dev) if rep is not None else ""
        if self._refusal:
            text, color = self._refusal, MUTED
        elif not label:
            text, color = "No emulated device is running.", MUTED
        elif self._reading:
            text, color = f"Reading {self._reading}'s onions…", MUTED
        elif rep is None:
            text = (f"Press Read onions to read {label}'s onion addresses."
                    if can_read else f"{label} is not running, so it has no onions to read.")
            color = MUTED
        else:
            words = emulated_onions.describe(rep)
            lines = [] if rep.state == emulated_onions.STATE_OK else words[:1]
            if rep.state == emulated_onions.STATE_OK and rep.unreadable_files:
                lines.append(words[-1])
            if stale:
                lines.insert(0, f"Stale: {stale}.")
            text = "\n".join(lines)
            color = WARN if (stale or rep.state != emulated_onions.STATE_OK) else MUTED
        self.note.setText(text)
        self.note.setStyleSheet(f"color: {color};")
        self.note.setVisible(bool(text))
        onions = rep.onions if (rep is not None and not self._reading) else []
        self._paint_rows(onions, stale=bool(stale))

    def _paint_rows(self, onions, stale: bool) -> None:
        key = (tuple(onions), stale)
        if key == self._shown:
            return
        self._shown = key
        while self.grid.count():
            item = self.grid.takeAt(0)
            w = item.widget()
            if w is not None:
                w.setParent(None)
                w.deleteLater()
        self._rows = {}
        for r, o in enumerate(onions):
            who = QtWidgets.QLabel("the mesh's own (primary)" if o.primary else o.slug)
            # elided in the middle to its cell; the whole address is the tooltip,
            # and Copy copies it whole
            addr = _ElidedAddress(o.url)
            open_b = QtWidgets.QPushButton("Open in Tor Browser")
            argv = mesh_controls.tor_browser_argv(o.url)
            if stale:
                open_b.setEnabled(False)
                open_b.setToolTip("This onion was read from an earlier run of the "
                                  "device; read it again first.")
            elif argv:
                open_b.setToolTip(_ONION_OPEN_TIP.format(login=o.url, cmd=argv[0]))
            else:
                open_b.setEnabled(False)
                open_b.setToolTip(mesh_controls.tor_browser_missing_reason())
            open_b.clicked.connect(lambda _c=False, u=o.url: self._open(u))
            copy_b = QtWidgets.QPushButton("Copy")
            copy_b.setToolTip(_ONION_COPY_TIP.format(login=o.url))
            copy_b.clicked.connect(lambda _c=False, u=o.url: self._copy(u))
            for c, w in enumerate((who, addr, open_b, copy_b)):
                self.grid.addWidget(w, r, c)
            self._rows[o.address] = (open_b, copy_b)

    def _open(self, url: str) -> None:
        why = self._open_fn(url)
        if why:
            self.note.setText(why)
            self.note.setStyleSheet(f"color: {WARN};")
            self.note.setVisible(True)

    def _copy(self, url: str) -> None:
        cb = QtWidgets.QApplication.clipboard()
        if cb is not None:
            cb.setText(url)
        self.note.setText(f"Copied {url} — paste it into Tor Browser.")
        self.note.setStyleSheet(f"color: {MUTED};")
        self.note.setVisible(True)
