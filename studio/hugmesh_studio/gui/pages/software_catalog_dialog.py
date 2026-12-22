"""SoftwareCatalogDialog — a Discover-style browser over the whole Gentoo tree and Flathub.

Search on top, results on the left, the selected program's details on the right, and one button
per way to install it: native (a Portage package, built into the image) or Flatpak (installed
from Flathub on first boot). A way that does not exist for the image's architecture is shown
disabled with the reason. Choosing adds the program to the image's Desktop spec, the same record
the Desktop step's own app table edits; nothing new is stored.

The catalogs come from ``emerge --sync`` (Portage) and Flathub's AppStream feeds, both fetched
only when a person presses a Refetch button, and cached (core/portage_catalog.py,
core/flathub_catalog.py). Screenshots and icons are NOT downloaded: the Studio fetches nothing
on its own, so the page names how many screenshots there are and links to the app's page.
"""
from __future__ import annotations

import copy
import threading
import time

from ..qt import Qt, QtCore, QtGui, QtWidgets, Signal
from .. import mochi, theme_kit
from ...core import desktop_spec as ds
from ...core import flathub_catalog, portage_catalog
from ...core import software_catalog as sc

_SOURCES = (("all", "All sources"), ("native", "Native (Portage)"), ("flatpak", "Flatpak (Flathub)"))
_RESULT_LIMIT = 80


def _age(seconds) -> str:
    if seconds is None:
        return "never"
    d = int(seconds // 86400)
    return "today" if d < 1 else f"{d} day{'s' if d != 1 else ''} ago"


class _Fetcher(QtCore.QObject):
    """Runs a refetch on a worker thread; the dialog hears about it through signals."""
    line = Signal(str)
    done = Signal(str, str)        # which, error ("" = ok)

    def run(self, which: str) -> None:
        def work():
            try:
                if which in ("portage", "both"):
                    portage_catalog.refetch(self.line.emit)
                if which in ("flathub", "both"):
                    flathub_catalog.refetch(self.line.emit)
                self.done.emit(which, "")
            except Exception as exc:                          # noqa: BLE001 — shown, never raised
                self.done.emit(which, str(exc))
        threading.Thread(target=work, daemon=True).start()


class _ResultRow(QtWidgets.QWidget):
    def __init__(self, entry: sc.Entry, installed: list[str]):
        super().__init__()
        lay = QtWidgets.QVBoxLayout(self)
        lay.setContentsMargins(theme_kit.SPACE["s"], theme_kit.SPACE["xs"], theme_kit.SPACE["s"], theme_kit.SPACE["xs"])
        lay.setSpacing(1)
        top = QtWidgets.QHBoxLayout()
        name = QtWidgets.QLabel(f"<b>{_esc(entry.name)}</b>")
        top.addWidget(name)
        for how in entry.sources:
            chip = QtWidgets.QLabel("Native" if how == "native" else "Flatpak")
            chip.setStyleSheet(f"color: {theme_kit.accent(self.palette()).name()}; font-size: 10px;")
            top.addWidget(chip)
        if installed:
            added = QtWidgets.QLabel("✓ added")
            added.setStyleSheet("font-size: 10px;")
            top.addWidget(added)
        top.addStretch(1)
        lay.addLayout(top)
        summ = QtWidgets.QLabel(_esc(entry.summary or "(no description)"))
        summ.setStyleSheet(f"color: {theme_kit.muted_color(self.palette()).name()};")
        summ.setWordWrap(False)
        lay.addWidget(summ)


def _esc(s: str) -> str:
    return (s or "").replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


class SoftwareCatalogDialog(QtWidgets.QDialog):
    """Read :attr:`spec` after ``exec()`` returns accepted: it is the Desktop spec with the
    chosen apps added (a deep copy of what was passed in, so Cancel changes nothing)."""

    def __init__(self, spec: ds.DesktopSpec, view, parent=None):
        super().__init__(parent)
        self.spec = copy.deepcopy(spec)
        self.view = view
        self.arch = ds.image_arch(view)
        self.entries: list[sc.Entry] = []
        self.current: sc.Entry | None = None
        self.setWindowTitle("Software catalog")
        self.resize(1040, 680)

        root = QtWidgets.QVBoxLayout(self)
        root.setSpacing(theme_kit.SPACE["m"])
        root.addWidget(theme_kit.PageHeader(
            "Software catalog",
            f"Everything in the Gentoo tree and on Flathub, for an {self.arch} image. "
            "Pick how each program is installed.", mochi.mochi_pixmap(48, 1.0)))

        bar = QtWidgets.QHBoxLayout()
        self.search = QtWidgets.QLineEdit()
        self.search.setPlaceholderText("Search programs, e.g. browser, editor, terminal")
        self.search.setClearButtonEnabled(True)
        self.source = QtWidgets.QComboBox()
        for key, label in _SOURCES:
            self.source.addItem(label, key)
        self.refetch_btn = QtWidgets.QToolButton()
        self.refetch_btn.setText("Refetch catalogs")
        self.refetch_btn.setPopupMode(QtWidgets.QToolButton.ToolButtonPopupMode.MenuButtonPopup)
        menu = QtWidgets.QMenu(self.refetch_btn)
        menu.addAction("Portage tree (emerge --sync)").triggered.connect(lambda: self._refetch("portage"))
        menu.addAction("Flathub apps").triggered.connect(lambda: self._refetch("flathub"))
        self.refetch_btn.setMenu(menu)
        self.refetch_btn.clicked.connect(lambda: self._refetch("both"))
        bar.addWidget(self.search, 1)
        bar.addWidget(self.source)
        bar.addWidget(self.refetch_btn)
        root.addLayout(bar)
        self.status = QtWidgets.QLabel("")
        self.status.setStyleSheet(f"color: {theme_kit.muted_color(self.palette()).name()};")
        root.addWidget(self.status)

        self.empty = QtWidgets.QWidget()
        el = QtWidgets.QVBoxLayout(self.empty)
        el.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.empty_mochi = mochi.MochiLabel(120)
        self.empty_text = QtWidgets.QLabel("")
        self.empty_text.setAlignment(Qt.AlignmentFlag.AlignCenter)
        self.empty_text.setWordWrap(True)
        el.addWidget(self.empty_mochi, 0, Qt.AlignmentFlag.AlignHCenter)
        el.addWidget(self.empty_text)

        self.results = QtWidgets.QListWidget()
        self.results.setUniformItemSizes(False)
        self.results.currentRowChanged.connect(self._select)
        self.detail = QtWidgets.QScrollArea()
        self.detail.setWidgetResizable(True)
        self.detail.setFrameShape(QtWidgets.QFrame.Shape.NoFrame)
        self.detail_host = QtWidgets.QWidget()
        self.detail_lay = QtWidgets.QVBoxLayout(self.detail_host)
        self.detail_lay.setAlignment(Qt.AlignmentFlag.AlignTop)
        self.detail.setWidget(self.detail_host)
        self.split = QtWidgets.QSplitter()
        self.split.addWidget(self.results)
        self.split.addWidget(self.detail)
        self.split.setStretchFactor(0, 2)
        self.split.setStretchFactor(1, 3)
        self.stack = QtWidgets.QStackedLayout()
        holder = QtWidgets.QWidget()
        holder.setLayout(self.stack)
        self.stack.addWidget(self.split)
        self.stack.addWidget(self.empty)
        root.addWidget(holder, 1)

        foot = QtWidgets.QHBoxLayout()
        self.count = QtWidgets.QLabel("")
        foot.addWidget(self.count, 1)
        box = QtWidgets.QDialogButtonBox(QtWidgets.QDialogButtonBox.StandardButton.Ok
                                         | QtWidgets.QDialogButtonBox.StandardButton.Cancel)
        box.accepted.connect(self.accept)
        box.rejected.connect(self.reject)
        foot.addWidget(box)
        root.addLayout(foot)

        self._fetcher = _Fetcher()
        self._fetcher.line.connect(self._on_line)
        self._fetcher.done.connect(self._on_done)
        self._debounce = QtCore.QTimer(self)
        self._debounce.setSingleShot(True)
        self._debounce.setInterval(220)
        self._debounce.timeout.connect(self.refresh)
        self.search.textChanged.connect(lambda *_: self._debounce.start())
        self.source.currentIndexChanged.connect(lambda *_: self.refresh())
        self.refresh()

    # ── data ──
    def _status_text(self) -> str:
        st = sc.status()
        p, f = st["portage"], st["flathub"]
        return (f"Portage: {p['count']:,} packages, fetched {_age(p['age_s'])}"
                if p["present"] else "Portage: not fetched yet") + "    ·    " + \
               (f"Flathub: {f['count']:,} apps, fetched {_age(f['age_s'])}"
                if f["present"] else "Flathub: not fetched yet")

    def refresh(self) -> None:
        self.status.setText(self._status_text())
        st = sc.status()
        if not st["portage"]["present"] and not st["flathub"]["present"]:
            self.empty_text.setText(
                "The catalogs have not been fetched yet.\n"
                "Press “Refetch catalogs” to download the Gentoo tree (emerge --sync, in the build "
                "image) and the Flathub app list. Nothing is fetched until you do.")
            self.stack.setCurrentWidget(self.empty)
            self._update_count()
            return
        self.entries = sc.browse(self.search.text(), arch=self.arch, source=self.source.currentData(),
                                 limit=_RESULT_LIMIT)
        self.results.clear()
        for e in self.entries:
            item = QtWidgets.QListWidgetItem()
            row = _ResultRow(e, sc.spec_installed(self.spec, e))
            item.setSizeHint(row.sizeHint())
            self.results.addItem(item)
            self.results.setItemWidget(item, row)
        if not self.entries:
            self.empty_text.setText("Nothing matches that search.")
            self.stack.setCurrentWidget(self.empty)
        else:
            self.stack.setCurrentWidget(self.split)
            self.results.setCurrentRow(0)
        self._update_count()

    def _update_count(self) -> None:
        n = len(self.spec.apps)
        self.count.setText(f"{n} app{'s' if n != 1 else ''} in this image's Desktop spec")

    # ── detail ──
    def _clear_detail(self) -> None:
        while self.detail_lay.count():
            w = self.detail_lay.takeAt(0).widget()
            if w:
                w.deleteLater()

    def _select(self, row: int) -> None:
        self._clear_detail()
        if row < 0 or row >= len(self.entries):
            self.current = None
            return
        e = self.entries[row]
        self.current = e
        title = QtWidgets.QLabel(f"<span style='font-size:20px'><b>{_esc(e.name)}</b></span>")
        self.detail_lay.addWidget(title)
        if e.summary:
            self.detail_lay.addWidget(self._muted(_esc(e.summary)))
        # install options
        opts = sc.options(e, self.view)
        have = sc.spec_installed(self.spec, e)
        self.option_buttons: dict[str, QtWidgets.QPushButton] = {}
        for o in opts:
            how = o["delivery"]
            btn = QtWidgets.QPushButton()
            label = "Native (Portage)" if how == "native" else "Flatpak (Flathub)"
            added = how in have
            btn.setText((f"Remove {label}" if added else f"Add {label}"))
            btn.setEnabled(o["ok"] or added)
            if not o["ok"]:
                btn.setToolTip(o["why"])
            elif o["stability"] == "testing":
                btn.setToolTip(f"Testing on {self.arch}: needs ~{self.arch} in package.accept_keywords "
                               "(the Desktop step's emerge --pretend check offers it).")
            btn.clicked.connect(lambda _=False, h=how: self._toggle(h))
            self.option_buttons[how] = btn
            self.detail_lay.addWidget(btn)
            if not o["ok"]:
                self.detail_lay.addWidget(self._muted(_esc(o["why"])))
            elif o["stability"] == "testing":
                self.detail_lay.addWidget(self._muted(
                    f"Native is a testing package on {self.arch}; it needs a keyword, which the "
                    "pretend check can add."))
        # description + facts
        if e.description and e.description != e.summary:
            d = QtWidgets.QLabel(_esc(e.description).replace("\n", "<br>"))
            d.setWordWrap(True)
            d.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
            self.detail_lay.addWidget(d)
        facts = []
        if e.developer:
            facts.append(("Developer", _esc(e.developer)))
        if e.license:
            facts.append(("License", _esc(e.license)))
        if e.categories:
            facts.append(("Categories", _esc(", ".join(c for c in dict.fromkeys(e.categories) if c))))
        if e.native:
            facts.append(("Portage", f"{_esc(e.native['cp'])} {_esc(e.native.get('latest', ''))} "
                                     f"(slot {_esc(e.native.get('slot', '') or '0')}, "
                                     f"{e.native.get('versions', 1)} version(s))"))
        if e.flatpak:
            fl = e.flatpak
            facts.append(("Flatpak", f"{_esc(fl['app_id'])} {_esc(fl.get('latest', ''))}"
                                     + (f", released {_esc(fl['released'])}" if fl.get("released") else "")
                                     + (f"; for {_esc(', '.join(fl.get('arches') or []))}" if fl.get("arches") else "")))
        if e.screenshots:
            facts.append(("Screenshots", f"{len(e.screenshots)} on its Flathub page (not downloaded here)"))
        if e.homepage and e.homepage.startswith(("https://", "http://")):
            facts.append(("Homepage", f'<a href="{_esc(e.homepage)}">{_esc(e.homepage)}</a>'))
        for k, v in facts:
            lab = QtWidgets.QLabel(f"<b>{k}</b>&nbsp;&nbsp;{v}")
            lab.setWordWrap(True)
            lab.setOpenExternalLinks(True)
            lab.setTextInteractionFlags(Qt.TextInteractionFlag.TextBrowserInteraction)
            self.detail_lay.addWidget(lab)
        if e.native and e.native.get("iuse"):
            flags = portage_catalog.use_flags(e.native["iuse"])
            if flags:
                shown = ", ".join(("+" if on else "") + f for f, on in flags[:30]) + (" …" if len(flags) > 30 else "")
                self.detail_lay.addWidget(self._muted(f"USE flags ({len(flags)}; + is on by default): {_esc(shown)}"))
        self.detail_lay.addStretch(1)

    def _muted(self, html: str) -> QtWidgets.QLabel:
        lab = QtWidgets.QLabel(html)
        lab.setWordWrap(True)
        lab.setStyleSheet(f"color: {theme_kit.muted_color(self.palette()).name()};")
        return lab

    def _toggle(self, how: str) -> None:
        e = self.current
        if e is None:
            return
        if how in sc.spec_installed(self.spec, e):
            sc.spec_remove(self.spec, e, how)
        else:
            sc.spec_add(self.spec, e, how)
        row = self.results.currentRow()
        self._update_count()
        # redraw this row's "added" chip and the buttons
        item = self.results.item(row)
        if item is not None:
            w = _ResultRow(e, sc.spec_installed(self.spec, e))
            item.setSizeHint(w.sizeHint())
            self.results.setItemWidget(item, w)
        self._select(row)

    # ── refetch ──
    def _refetch(self, which: str) -> None:
        self.refetch_btn.setEnabled(False)
        self.status.setText("Fetching… (this can take a few minutes the first time)")
        self._fetcher.run(which)

    def _on_line(self, line: str) -> None:
        self.status.setText(line[-140:])

    def _on_done(self, which: str, err: str) -> None:
        self.refetch_btn.setEnabled(True)
        self.refresh()
        if err:
            self.status.setText(f"Refetch failed: {err}")
