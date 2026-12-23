"""The "Set up this PC" window: a tree of checkboxes, the virtualization check, Install.

Every decision lives in :mod:`hugmesh_studio.core.windows_setup` (Qt-free, directly
tested): what is required, what may be ticked, what the check says, what the script
runs. This file draws that and polls the script's progress file.

It is opened by ``hugmesh-studio.exe --setup-pc`` (the MSI's last page does that) and
by a default Windows start with something required missing. It is a startup window,
never page logic, and it reports every refusal inline: no message boxes.
"""
from __future__ import annotations

import html
import os
import subprocess
import textwrap

from .qt import Qt, QtCore, QtGui, QtWidgets
from .styles import MUTED, OK, WARN
from ..core import windows_setup as ws

TITLE = "Set up this PC"
INTRO = ("HugMesh Image Studio needs a few other programs to build images. Ticked "
         "parts are installed when you press Install. Windows asks once for "
         "permission; nothing else asks you anything, and no windows pop up.")
LICENCE_NOTE = (
    "Installing accepts each program's licence. Docker Desktop is free for personal "
    "use, education, non-commercial open source and businesses with fewer than 250 "
    "employees and less than $10 million a year in revenue; larger organizations need "
    "a paid Docker subscription "
    "(<a href=\"https://www.docker.com/legal/docker-subscription-service-agreement/\">"
    "the agreement</a>).")
DONT_ASK = "Don't open this when the Studio starts"
FIXED = "Can't be changed here."


def accessible_description(c) -> str:
    """What a screen reader says after a row's name: its status, and whether the
    check box can be changed (a greyed row looks fixed but is not announced so)."""
    text = c.note.rstrip(".") + "."
    return text if c.enabled else f"{text} {FIXED}"
ALL_SET = ("Everything the Studio needs is already installed. You can tick optional "
           "extras below to add them.")
BLOCKED = ("Docker and WSL2 can't be installed on this PC until hardware virtualization "
           "is turned on: see the warning below.")
CLOSING = ("Parts are still installing. Closing this window does not stop them, but the "
           "Studio cannot use them until they finish. It opens this window again after "
           "the next restart to check everything.")
POLL_MS = 1000
DEFAULT_SIZE = (860, 740)
BANNER_MAX = 260
WRAP = 64

_STATE_WORDS = {"running": "Installing…", "done": "Installed", "failed": "Failed"}


def _wrap(s: str) -> str:
    return "\n".join(textwrap.wrap(s, WRAP))


def warning_html(v: ws.VirtVerdict) -> str:
    """The verdict as the banner shows it (same words as ``VirtVerdict.text``)."""
    colour = WARN if v.state != ws.OK else OK
    out = [f'<b style="color:{colour}">{html.escape(v.headline)}</b>']
    if v.why:
        out.append(f"<p>{html.escape(v.why)}</p>")
    if v.how_to_fix:
        out.append("<p><b>How to turn it on:</b></p><ol>"
                   + "".join(f"<li>{html.escape(s)}</li>" for s in v.how_to_fix)
                   + "</ol>")
    if v.still_works:
        out.append("<p><b>Without Docker the Studio still lets you:</b></p><ul>"
                   + "".join(f"<li>{html.escape(s)}</li>" for s in v.still_works)
                   + "</ul>")
    if v.to_enable and not v.blocks_docker:
        out.append(f'<br><span style="color:{MUTED}">Turning on WSL2 needs a restart of this '
                   f"PC at the end; the Studio reopens this window afterwards.</span>")
    return "".join(out)


class WindowsSetupDialog(QtWidgets.QDialog):
    """``facts``/``status``/``launcher``/``restart``/``redetect`` are injectable so the
    tests never touch the real machine."""

    def __init__(self, state_dir: str, *, facts: ws.VirtFacts | None = None,
                 status: dict | None = None, launcher=None, restart=None,
                 redetect=None, parent=None):
        super().__init__(parent)
        self.setWindowTitle(f"{TITLE} — HugMesh Image Studio")
        self.state_dir = state_dir
        self.facts = facts if facts is not None else ws.probe_virtualization()
        self.verdict = ws.assess_virtualization(self.facts)
        self._redetect = redetect or (lambda: ws.detect(self.facts))
        self.status = dict(status) if status is not None else self._redetect()
        self._launcher = launcher or ws.launch
        self._restart = restart or (lambda: subprocess.Popen(ws.RESTART_ARGV))
        self.status_path = os.path.join(state_dir, "windows-setup", "status.jsonl")
        self._items: dict[str, QtWidgets.QTreeWidgetItem] = {}
        self._end = None
        self._scripts = 1
        self._started: list = []
        self._todo: list[str] = []
        self._close_warned = False
        self._filling = False
        self._main_action = "install"
        self._build()
        self._fill()
        self.resize(*DEFAULT_SIZE)

    # ── layout ───────────────────────────────────────────────────────────────────
    def _build(self):
        lay = QtWidgets.QVBoxLayout(self)
        head = QtWidgets.QLabel(f"<h2>{TITLE}</h2>")
        lay.addWidget(head)
        intro = QtWidgets.QLabel(INTRO)
        intro.setWordWrap(True)
        lay.addWidget(intro)
        # Where the person looks first: what this window will do, or that it has
        # nothing left to do (a greyed Install alone read as "broken" on a real PC).
        self.summary = QtWidgets.QLabel("")
        self.summary.setObjectName("setupSummary")
        self.summary.setWordWrap(True)
        lay.addWidget(self.summary)

        self.banner = QtWidgets.QLabel(warning_html(self.verdict))
        self.banner.setObjectName("virtBanner")
        self.banner.setWordWrap(True)
        self.banner.setTextFormat(Qt.TextFormat.RichText)
        if self.verdict.state != ws.OK:
            self.banner.setStyleSheet(
                f"QLabel#virtBanner {{ border: 1px solid {WARN}; border-radius: 6px; "
                f"padding: 8px; }}")
        if self.verdict.blocks_docker:
            # The warning is long (why, four firmware steps, what still works): give it
            # its own scroll so the tree keeps room on a 768-pixel-high laptop screen.
            box = QtWidgets.QScrollArea()
            box.setObjectName("virtScroll")
            box.setWidgetResizable(True)
            box.setFrameShape(QtWidgets.QFrame.Shape.NoFrame)
            box.setWidget(self.banner)
            box.setMaximumHeight(BANNER_MAX)
            box.setMinimumHeight(min(BANNER_MAX, 200))
            lay.addWidget(box)
        else:
            lay.addWidget(self.banner)

        self.tree = QtWidgets.QTreeWidget()
        self.tree.setColumnCount(2)
        self.tree.setHeaderLabels(["Part", "Status"])
        self.tree.setUniformRowHeights(False)
        self.tree.setRootIsDecorated(True)
        self.tree.setSelectionMode(QtWidgets.QAbstractItemView.SelectionMode.SingleSelection)
        self.tree.header().setSectionResizeMode(0, QtWidgets.QHeaderView.ResizeMode.Stretch)
        self.tree.header().setSectionResizeMode(
            1, QtWidgets.QHeaderView.ResizeMode.ResizeToContents)
        self.tree.header().setStretchLastSection(False)
        self.tree.itemChanged.connect(self._on_item_changed)
        lay.addWidget(self.tree, 1)

        lic = QtWidgets.QLabel(LICENCE_NOTE)
        lic.setWordWrap(True)
        lic.setOpenExternalLinks(True)
        lic.setStyleSheet(f"color:{MUTED}")
        lay.addWidget(lic)

        self.note = QtWidgets.QLabel("")
        self.note.setObjectName("setupNote")
        self.note.setWordWrap(True)
        lay.addWidget(self.note)

        row = QtWidgets.QHBoxLayout()
        self.dont_ask = QtWidgets.QCheckBox(DONT_ASK)
        self.dont_ask.setChecked(ws.dismissed(self.state_dir))
        self.dont_ask.toggled.connect(lambda on: ws.set_dismissed(self.state_dir, on))
        row.addWidget(self.dont_ask)
        row.addStretch(1)
        self.later_btn = QtWidgets.QPushButton("Not now")
        self.later_btn.clicked.connect(self.reject)
        self.restart_btn = QtWidgets.QPushButton("Restart now")
        self.restart_btn.clicked.connect(self._do_restart)
        self.restart_btn.setVisible(False)
        self.install_btn = QtWidgets.QPushButton("Install")
        self.install_btn.setDefault(True)
        self.install_btn.clicked.connect(self._main_clicked)
        for b in (self.later_btn, self.restart_btn, self.install_btn):
            row.addWidget(b)
        lay.addLayout(row)

        self._timer = QtCore.QTimer(self)
        self._timer.setInterval(POLL_MS)
        self._timer.timeout.connect(self.poll)

    def _fill(self):
        self._filling = True
        self.tree.clear()
        self._items.clear()
        picks = ws.choices(self.status, self.verdict)
        bold = QtGui.QFont(self.tree.font())
        bold.setBold(True)
        for group in ws.GROUPS:
            g = ws.BY_KEY[group]
            top = QtWidgets.QTreeWidgetItem([g.title + "\n" + _wrap(g.purpose), ""])
            top.setFont(0, bold)
            self.tree.addTopLevelItem(top)
            self._items[group] = top
            for item in ws.children(group):
                c = picks[item.key]
                node = QtWidgets.QTreeWidgetItem(
                    [_wrap(item.title) + "\n" + _wrap(item.purpose), c.note])
                node.setData(0, Qt.ItemDataRole.UserRole, item.key)
                flags = Qt.ItemFlag.ItemIsUserCheckable | Qt.ItemFlag.ItemIsSelectable
                if c.enabled:
                    flags |= Qt.ItemFlag.ItemIsEnabled
                node.setFlags(flags)
                node.setCheckState(0, Qt.CheckState.Checked if c.checked
                                   else Qt.CheckState.Unchecked)
                node.setToolTip(0, item.purpose)
                # Screen readers do not hear the grey: say it.
                node.setData(0, Qt.ItemDataRole.AccessibleDescriptionRole,
                             accessible_description(c))
                node.setToolTip(1, c.note)
                if c.note.startswith("Can't"):
                    node.setForeground(1, QtGui.QBrush(QtGui.QColor(WARN)))
                elif self.status.get(item.key) == ws.INSTALLED:
                    node.setForeground(1, QtGui.QBrush(QtGui.QColor(OK)))
                top.addChild(node)
                self._items[item.key] = node
            top.setExpanded(True)
        first = next((n for k, n in self._items.items()
                      if k not in ws.GROUPS and n.flags() & Qt.ItemFlag.ItemIsEnabled), None)
        if first is not None:
            # Space works as soon as Tab lands here. The keyboard is also the screen
            # reader's way in: Qt's accessibility "toggle" on a cell changes the
            # selection, not the check box (measured through UI Automation).
            self.tree.setCurrentItem(first)
        self._filling = False
        self._refresh_install_button()

    # ── reading the tree ─────────────────────────────────────────────────────────
    def wanted(self) -> list[str]:
        return [k for k, node in self._items.items()
                if k not in ws.GROUPS and node.checkState(0) == Qt.CheckState.Checked]

    def planned(self) -> list[str]:
        return ws.plan(self.status, self.verdict, self.wanted())

    def _on_item_changed(self, *_):
        if not self._filling:
            self._refresh_install_button()

    def _refresh_install_button(self):
        """The main button and the summary line, from what pressing it would do. With
        work to do it reads "Install (N)"; with none it is an enabled "Done" (or
        "Close" when the rest cannot be installed here), never a greyed Install."""
        if self._timer.isActive():
            return
        todo = self.planned()
        missing = ws.required_missing(self.status)
        if todo:
            self._main_action = "install"
            self.install_btn.setText(f"Install ({len(todo)})")
            self.install_btn.setToolTip("Installs: " + ", ".join(
                ws.BY_KEY[k].title for k in todo))
        else:
            self._main_action = "close"
            self.install_btn.setText("Close" if missing else "Done")
            self.install_btn.setToolTip("")
        self.install_btn.setEnabled(True)
        self.later_btn.setVisible(bool(todo))
        if not missing:
            colour, text = OK, ALL_SET
        elif self.verdict.blocks_docker:
            colour, text = WARN, BLOCKED
        else:
            colour, text = "", ("Press Install to set up what the Studio still needs: "
                                + ", ".join(ws.BY_KEY[k].title for k in missing) + ".")
        style = f"color:{colour};" if colour else ""
        self.summary.setText(f'<b style="{style}">{html.escape(text)}</b>')

    def _main_clicked(self):
        if self._main_action == "install":
            self.start_install()
        else:
            self.accept()

    # ── installing ───────────────────────────────────────────────────────────────
    def start_install(self) -> bool:
        todo = self.planned()
        if not todo:
            self._refresh_install_button()
            return False
        try:
            os.makedirs(os.path.dirname(self.status_path), exist_ok=True)
            with open(self.status_path, "w", encoding="utf-8"):
                pass
            self._started = list(self._launcher(todo, self.status_path) or [])
        except (ws.LaunchRefused, OSError) as exc:
            self.note.setText(f'<span style="color:{WARN}">{html.escape(str(exc))}</span>')
            return False
        self._end = None
        self._scripts = ws.script_count(todo)
        self._todo = todo
        self._close_warned = False
        self.later_btn.setText("Close")
        self.install_btn.setEnabled(False)
        self.install_btn.setText("Installing…")
        self.tree.setEnabled(False)
        names = ", ".join(ws.BY_KEY[k].title for k in todo)
        self.note.setText(f"Installing: {html.escape(names)}. This can take a while; "
                          f"you can keep using the PC.")
        self._timer.start()
        return True

    def poll(self):
        # Asked before the file is read: a script that ends in between has then
        # already written its end line, and is not taken for a dead one.
        alive = not self._started or ws.any_running(self._started)
        lines = ws.read_status(self.status_path)
        end = ws.overall_end(lines, self._scripts)
        if end is None and not alive:
            lines = ws.close_out(lines, self._todo)
            end = ws.overall_end(lines, 1) or {"step": "_end", "state": "done", "detail": ""}
        steps, _ = ws.summarize(lines)
        for key, d in steps.items():
            node = self._items.get(key)
            if node is None:
                continue
            word = _STATE_WORDS.get(d.get("state"), str(d.get("state")))
            detail = d.get("detail") or ""
            node.setText(1, f"{word} ({detail})" if detail and word != "Installing…"
                         else word)
            if d.get("state") == "failed":
                node.setForeground(1, QtGui.QBrush(QtGui.QColor(WARN)))
        if end is None:
            return
        self._timer.stop()
        self._end = end
        self.later_btn.setText("Not now")
        ws.refresh_path()
        self.tree.setEnabled(True)
        failed = [ws.BY_KEY[k].title for k, d in steps.items()
                  if d.get("state") == "failed" and k in ws.BY_KEY]
        reboot = end.get("state") == "reboot"
        if reboot:
            ws.register_resume(ws.resume_command())
            self.restart_btn.setVisible(True)
            self.restart_btn.setDefault(True)
            self.later_btn.setText("Restart later")
            msg = ("Restart this PC to finish. The Studio opens this window again "
                   "after the restart to check everything.")
        else:
            msg = "Done."
        if failed:
            # Keep each row's reason on screen (no refill) and let Install try again.
            self._refresh_install_button()
            msg += (f' <span style="color:{WARN}">Not installed: '
                    f"{html.escape(', '.join(failed))}. Press Install to try again; the "
                    f"reason is beside each one.</span>")
        elif not reboot:
            self.status = self._redetect()
            self._fill()
        else:
            self.install_btn.setVisible(False)      # Restart now is the next step
        self.note.setText(msg)

    def reject(self):
        """Not now, Esc and the title bar's X. While parts are installing the first one
        only says what closing means; the second closes, and has the window come back
        after the next restart, since nobody is left here to offer it."""
        if self._timer.isActive():
            if not self._close_warned:
                self._close_warned = True
                self.later_btn.setText("Close anyway")
                self.note.setText(CLOSING)
                return
            self._timer.stop()
            ws.register_resume(ws.resume_command())
        super().reject()

    def _do_restart(self):
        try:
            self._restart()
        except OSError as exc:
            self.note.setText(f'<span style="color:{WARN}">Could not restart: '
                              f"{html.escape(str(exc))}. Restart from the Start "
                              f"menu.</span>")
