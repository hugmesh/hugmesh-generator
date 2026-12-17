"""StepNav — the wizard's left-hand step list (side nav).

QWizard's ModernStyle gives a *side widget* slot to the left of the page. This fills it
with the steps already walked, the current one highlighted, so the operator can see
where they are and step BACK to any earlier screen in one click. It can be collapsed
to a thin rail to give the page the room back (the default on a narrow screen).

Going back is done with the wizard's own ``back()`` repeated until the target is
current. That keeps every page's own back-handling (cleanupPage, history) in charge,
and it can only ever reach a page that was really visited. Going FORWARD by click is
deliberately not offered: a later page's inputs depend on what the earlier pages
commit, so forward stays on Next.

Qt duality: every slot is exception-guarded (an escaping exception in a PyQt6 slot
calls qFatal).
"""
from __future__ import annotations

import sys
import traceback

from .qt import Qt, QtCore, QtWidgets

__all__ = ["StepNav", "NARROW_SCREEN_PX"]

#: Below this available screen width the nav starts collapsed.
NARROW_SCREEN_PX = 1100
_OPEN_W = 190
_RAIL_W = 28


class StepNav(QtWidgets.QWidget):
    def __init__(self, wizard, *, collapsed: bool = False):
        super().__init__(wizard)
        self._wiz = wizard
        self._collapsed = bool(collapsed)
        self.setObjectName("studioStepNav")
        lay = QtWidgets.QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        self.toggle = QtWidgets.QToolButton(self)
        self.toggle.setAutoRaise(True)
        self.toggle.setAccessibleName("Show or hide the step list")
        self.toggle.clicked.connect(self._on_toggle)
        lay.addWidget(self.toggle, 0, Qt.AlignmentFlag.AlignRight)
        self.list = QtWidgets.QListWidget(self)
        self.list.setObjectName("studioStepList")
        self.list.setAccessibleName("Steps so far")
        self.list.setWordWrap(True)
        self.list.setStyleSheet("QListWidget::item { padding: 4px 2px; }")
        self.list.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.list.itemActivated.connect(self._on_item)
        self.list.itemClicked.connect(self._on_item)
        lay.addWidget(self.list, 1)
        wizard.currentIdChanged.connect(self._safe_refresh)
        self._apply_collapsed()
        self.refresh()

    # ── state ───────────────────────────────────────────────────────────────
    @property
    def collapsed(self) -> bool:
        return self._collapsed

    def set_collapsed(self, value: bool) -> None:
        self._collapsed = bool(value)
        self._apply_collapsed()

    def _apply_collapsed(self) -> None:
        self.list.setVisible(not self._collapsed)
        self.toggle.setText("»" if self._collapsed else "«")
        self.toggle.setToolTip("Show the step list" if self._collapsed
                               else "Hide the step list")
        self.setFixedWidth(_RAIL_W if self._collapsed else _OPEN_W)
        # QWizard sizes the side-widget column once per layout pass and caches it; a
        # style flip is the public way to make it lay out again at the new width.
        wiz = self._wiz
        QW = QtWidgets.QWizard.WizardStyle
        wiz.setWizardStyle(QW.ClassicStyle)
        wiz.setWizardStyle(QW.ModernStyle)

    def _on_toggle(self) -> None:
        try:
            self.set_collapsed(not self._collapsed)
        except Exception:
            _log("toggle")

    # ── content ─────────────────────────────────────────────────────────────
    def step_ids(self) -> list:
        """The visited pages in the order they were walked, ending at the current one."""
        wiz = self._wiz
        seen = []
        for pid in list(wiz.visitedIds()):
            if pid not in seen:
                seen.append(pid)
        cur = wiz.currentId()
        if cur >= 0 and cur not in seen:
            seen.append(cur)
        return seen

    def refresh(self) -> None:
        wiz = self._wiz
        cur = wiz.currentId()
        self.list.blockSignals(True)
        try:
            self.list.clear()
            for n, pid in enumerate(self.step_ids(), 1):
                page = wiz.page(pid)
                title = (page.title() if page is not None else "") or f"Step {n}"
                item = QtWidgets.QListWidgetItem(f"{n}. {title}")
                item.setData(Qt.ItemDataRole.UserRole, pid)
                if pid == cur:
                    f = item.font()
                    f.setBold(True)
                    item.setFont(f)
                    item.setToolTip("You are here")
                else:
                    item.setToolTip("Go back to this step")
                self.list.addItem(item)
                if pid == cur:
                    self.list.setCurrentItem(item)
        finally:
            self.list.blockSignals(False)

    def _safe_refresh(self, *_a) -> None:
        try:
            self.refresh()
        except Exception:
            _log("refresh")

    # ── going back ──────────────────────────────────────────────────────────
    def go_to(self, pid: int) -> bool:
        """Step back to visited page ``pid``. False when it is not an earlier step."""
        wiz = self._wiz
        hist = list(wiz.visitedIds())
        if pid == wiz.currentId() or pid not in hist:
            return False
        for _ in range(len(hist) + 1):          # bounded: never spin on a stuck page
            if wiz.currentId() == pid:
                return True
            before = wiz.currentId()
            wiz.back()
            if wiz.currentId() == before:
                return False
        return wiz.currentId() == pid

    def _on_item(self, item) -> None:
        try:
            pid = item.data(Qt.ItemDataRole.UserRole)
            if pid is not None:
                self.go_to(int(pid))
        except Exception:
            _log("go_to")


def _log(where: str) -> None:
    print(f"step_nav: swallowed exception in {where}", file=sys.stderr)
    traceback.print_exc(file=sys.stderr)
