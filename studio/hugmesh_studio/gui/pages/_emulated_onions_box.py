"""The mesh-emulation page's "Tor onions" box (#1179).

Pick a running emulated device, press Read, and see the onions its tor exported:
the mesh's own (primary) first, then one per domain, each with Copy and Open in Tor
Browser. The read is ``core.emulated_onions.read`` — one read-only ssh round trip on
the device's own channel — and runs off the GUI thread, because an ssh to a guest
that is still booting can take its whole timeout.

What the box never does: say "no onion" when the files were unreadable (it says
they were unreadable), or show an onion read from a device that has stopped or
restarted since as current (it says it is stale, and Open is greyed).

A NEW ADDRESS FOR ONE DOMAIN (#1642). Each domain's row (never the mesh's own) has
"New address…". Two clicks, both inline, as on the local Docker mesh: the first shows
``onion_renew.CONFIRM_SENTENCE`` under the rows with "Make a new address" and
"Cancel"; the second runs ``core.emulated_onions.rotate`` (the node's own
``hugmesh-tor-rotate``) off the GUI thread and shows the new address in the row. No
modal anywhere. A stale row cannot be renewed: read it again first.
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


_RENEW_TIP = ("Give this domain a new random Tor address on the device (the node's "
              "hugmesh-tor-rotate). You are asked first; the old address stops working.")


class _ReadRelay(QtCore.QObject):
    """Carries a read's report from its thread to the GUI thread."""
    done = Signal(object)
    #: (label, slug, RenewOutcome) of a finished rotation
    renewed = Signal(object)


class EmulatedOnionsBox(QtWidgets.QGroupBox):
    def __init__(self, parent=None, read_fn=None, open_fn=None, rotate_fn=None):
        super().__init__("Tor onions of a running device", parent)
        self._read_fn = read_fn or emulated_onions.read
        self._rotate_fn = rotate_fn or emulated_onions.rotate
        #: (label, slug) waiting for "Make a new address", or the one being made
        self._asking: tuple[str, str] | None = None
        self._renewing: tuple[str, str] | None = None
        #: slug -> its "New address…" button, for the rows on screen
        self._renew_buttons: dict[str, QtWidgets.QPushButton] = {}
        #: label -> (text, color) of its last rotation: kept across polls until the
        #: next read or the next ask, so the answer does not vanish on a repaint
        self._renew_note: dict[str, tuple[str, str]] = {}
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
        self._relay.renewed.connect(self._renew_done)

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
        # the second click: what happens, then "Make a new address" or "Cancel"
        self.confirm = QtWidgets.QWidget()
        self.confirm.setObjectName("emulated_onion_renew_confirm")
        cl = QtWidgets.QVBoxLayout(self.confirm)
        cl.setContentsMargins(0, 0, 0, 0)
        self.confirm_text = QtWidgets.QLabel()
        self.confirm_text.setWordWrap(True)
        self.confirm_text.setStyleSheet(f"color: {WARN};")
        cl.addWidget(self.confirm_text)
        cb = QtWidgets.QHBoxLayout()
        cb.setContentsMargins(0, 0, 0, 0)
        self.renew_go = QtWidgets.QPushButton("Make a new address")
        self.renew_go.setObjectName("emulated_onion_renew_go")
        self.renew_go.clicked.connect(self._renew_go)
        self.renew_cancel = QtWidgets.QPushButton("Cancel")
        self.renew_cancel.setObjectName("emulated_onion_renew_cancel")
        self.renew_cancel.clicked.connect(self._renew_cancel)
        cb.addWidget(self.renew_go)
        cb.addWidget(self.renew_cancel)
        cb.addStretch(1)
        cl.addLayout(cb)
        self.confirm.setVisible(False)
        lay.addWidget(self.confirm)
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

    def renew_button(self, slug: str):
        """The "New address…" button of that domain's row, or None (the mesh's own
        row has none)."""
        return self._renew_buttons.get(slug)

    def renewing(self) -> bool:
        return self._renewing is not None

    # ── the read ────────────────────────────────────────────────────────────────
    def _read_clicked(self) -> None:
        dev = self._devices.get(self.selected_label())
        if dev is None or self._reading:
            return
        self._reading = dev.label
        self._renew_note.pop(dev.label, None)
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
                    and dev.ssh_host_port > 0 and bool(dev.ssh_key) and not self._reading
                    and self._renewing is None)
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
        elif self._renewing is not None and self._renewing[0] == label:
            text = (f"Making a new Tor address for {self._renewing[1]} on {label} … "
                    "(Tor can take a minute)")
            color = MUTED
        elif label in self._renew_note and not stale:
            text, color = self._renew_note[label]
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
        if self._asking is not None and (self._asking[0] != label or stale
                                         or self._asking[1] not in
                                         [o.slug for o in onions]):
            self._asking = None
        self.confirm.setVisible(self._asking is not None)
        self._paint_rows(onions, stale=bool(stale))
        self._paint_renew(stale=bool(stale))

    def _paint_renew(self, stale: bool) -> None:
        busy = self._renewing is not None or self._reading
        for slug, b in self._renew_buttons.items():
            b.setEnabled(not stale and not busy and self._asking is None)
            if stale:
                b.setToolTip("This onion was read from an earlier run of the device; "
                             "read it again first.")
            else:
                b.setToolTip(_RENEW_TIP)
        self.renew_go.setEnabled(not busy)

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
        self._renew_buttons = {}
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
            cells = [who, addr, open_b, copy_b]
            if not o.primary:
                renew_b = QtWidgets.QPushButton("New address…")
                renew_b.setToolTip(_RENEW_TIP)
                renew_b.clicked.connect(lambda _c=False, s=o.slug: self._renew_ask(s))
                cells.append(renew_b)
                self._renew_buttons[o.slug] = renew_b
            for c, w in enumerate(cells):
                self.grid.addWidget(w, r, c)
            self._rows[o.address] = (open_b, copy_b)

    # ── a new address for one domain (#1642) ────────────────────────────────────────
    def _renew_ask(self, slug: str) -> None:
        if self._renewing is not None or self._reading:
            return
        label = self.selected_label()
        self._renew_note.pop(label, None)
        self._asking = (label, slug)
        self.confirm_text.setText(f"{slug} on {label}: "
                                  + emulated_onions.CONFIRM_SENTENCE)
        self.confirm.setVisible(True)
        self._paint_renew(stale=False)

    def _renew_cancel(self) -> None:
        self._asking = None
        self.confirm.setVisible(False)
        self._paint()

    def _renew_go(self) -> None:
        if self._asking is None or self._renewing is not None:
            return
        label, slug = self._asking
        dev = self._devices.get(label)
        self._asking = None
        self.confirm.setVisible(False)
        if dev is None:
            self._renew_note[label] = (f"Not changed: {label} is gone, so there is no "
                                       "channel to it.", WARN)
            self._paint()
            return
        self._renewing = (label, slug)
        self._paint()
        relay, rotate = self._relay, self._rotate_fn

        def work():
            try:
                out = rotate(dev, slug)
            except Exception as exc:  # noqa: BLE001 — rotate() never raises; belt and braces
                out = emulated_onions.RenewOutcome(False, f"{type(exc).__name__}: {exc}")
            relay.renewed.emit((label, slug, out))
        threading.Thread(target=work, name="onion-rotate", daemon=True).start()

    def _renew_done(self, result) -> None:
        label, slug, out = result
        self._renewing = None
        if out.ok and label in self._reports:
            self._reports[label] = emulated_onions.renamed(self._reports[label], slug,
                                                           out.new)
        self._renew_note[label] = (
            (f"{out.message}\nNew: https://{out.new}/\nRetired: {out.old}", MUTED)
            if out.ok else ("Not changed: " + out.message, WARN))
        self._paint()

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
