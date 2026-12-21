"""StepNav — the wizard's left-hand step list (side nav).

QWizard's ModernStyle gives a *side widget* slot to the left of the page. This fills it
with EVERY step of the route: the steps already walked, the current one in bold, and the
steps still to come greyed out, so the operator can see the whole journey, not only the
part behind them. It can be collapsed to a thin rail to give the page the room back (the
default on a narrow screen).

The steps still to come are a FORECAST (``StudioWizard.next_after``): the wizard's own
skip rules applied to what is committed now. A choice made on a later page can still
change them; the list is redrawn on every page change.

Going back is done with the wizard's own ``back()`` repeated until the target is
current. That keeps every page's own back-handling (cleanupPage, history) in charge,
and it can only ever reach a page that was really visited.

Going FORWARD by click is offered only to a step this flow has already reached once
(the person walked there with Next, then came back): the list presses Next page by page
up to it, so every page on the way commits and checks its inputs exactly as a Next press
would, and the walk stops at the first page that refuses. It never walks THROUGH a page
whose Next starts work (``StudioWizard.no_jump_ids``: the build and the local-mesh
bring-up). A step never reached stays greyed: its inputs depend on what the pages before
it commit, so the first visit is always by Next.

Qt duality: every slot is exception-guarded (an escaping exception in a PyQt6 slot
calls qFatal).
"""
from __future__ import annotations

import sys
import traceback

from .qt import Qt, QtCore, QtWidgets

__all__ = ["StepNav", "NARROW_SCREEN_PX", "NARROW_WINDOW_PX", "HIDE_WINDOW_PX"]

#: Below this available screen width the nav starts collapsed.
NARROW_SCREEN_PX = 1100
#: Below this WINDOW width the nav folds itself to the rail (until the person chooses).
#: The page needs the room: the front-door state line and the domain tables are measured
#: to fit above the fold at 640 px, and the list takes 190 of them.
NARROW_WINDOW_PX = 1200
#: Below this the list goes away entirely, rail included: at 640 px the 46 px a rail takes
#: (its width plus the side-widget margins) wrapped the front-door state line past the fold.
HIDE_WINDOW_PX = 720
_OPEN_W = 190
_RAIL_W = 28


class StepNav(QtWidgets.QWidget):
    def __init__(self, wizard, *, collapsed: bool = False):
        super().__init__(wizard)
        self._wiz = wizard
        self._collapsed = bool(collapsed)
        self._detached = False      # taken out of the wizard (very narrow window)
        self._manual = False        # the person pressed the toggle: stop folding for them
        #: every page this flow has been on (current or walked to with Next): a step
        #: still to come is clickable only when it is in here (see the module docstring)
        self._reached: set = set()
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
        self.list.setAccessibleName("Steps")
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
        self._relayout()

    def _relayout(self) -> None:
        # QWizard sizes the side-widget column once per layout pass and caches it; a
        # style flip is the public way to make it lay out again at the new width.
        wiz = self._wiz
        QW = QtWidgets.QWizard.WizardStyle
        wiz.setWizardStyle(QW.ClassicStyle)
        wiz.setWizardStyle(QW.ModernStyle)

    @property
    def detached(self) -> bool:
        return self._detached

    def fit_to_window(self, width: int) -> None:
        """Fold to the rail when the window is narrow and open again when it is wide, unless
        the person has pressed the toggle (their choice then stands)."""
        if getattr(self, "_fitting", False):
            return
        self._fitting = True            # the style flip below resizes the window again
        try:
            gone = width < HIDE_WINDOW_PX
            if gone != self._detached:
                # QWizard keeps the side column's margins while a widget is hidden in it;
                # taking the widget out frees them (it is only hidden, never deleted).
                self._detached = gone
                self._wiz.setSideWidget(None if gone else self)
                if not gone:
                    self.show()
                self._relayout()
            if self._manual or gone:
                return
            want = width < NARROW_WINDOW_PX
            if want != self._collapsed:
                self.set_collapsed(want)
        finally:
            self._fitting = False

    def _on_toggle(self) -> None:
        try:
            self._manual = True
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

    def future_ids(self) -> list:
        """The steps still to come after the current one, in order: the wizard's own
        forecast (``next_after``), bounded so a page whose nextId loops can never spin.
        [] for a wizard without the forecast."""
        wiz = self._wiz
        nxt = getattr(wiz, "next_after", None)
        if nxt is None:
            return []
        out: list = []
        behind = set(self.step_ids())
        pid = wiz.currentId()
        for _ in range(len(wiz.pageIds())):
            try:
                pid = nxt(pid)
            except Exception:
                _log("next_after")
                break
            if pid is None or pid < 0 or pid in behind or pid in out:
                break
            out.append(pid)
        return out

    def forget(self) -> None:
        """A fresh flow (the wizard restarted): no step is reached any more."""
        self._reached = set()
        self._safe_refresh()

    def _no_jump(self) -> set:
        fn = getattr(self._wiz, "no_jump_ids", None)
        try:
            return set(fn()) if fn is not None else set()
        except Exception:
            _log("no_jump_ids")
            return set()

    def can_go_forward(self, pid: int, future: "list | None" = None) -> bool:
        """True when a click may walk forward to step ``pid``: it is still to come, this
        flow reached it before, and no page on the way (the current one included, since
        its Next runs too) is one whose Next starts work."""
        future = self.future_ids() if future is None else future
        if pid not in future or pid not in self._reached:
            return False
        path = [self._wiz.currentId()] + future[:future.index(pid)]
        return not (set(path) & self._no_jump())

    def refresh(self) -> None:
        wiz = self._wiz
        cur = wiz.currentId()
        if cur >= 0:
            self._reached.add(cur)
        future = self.future_ids()
        self.list.blockSignals(True)
        try:
            self.list.clear()
            walked = self.step_ids()
            for n, pid in enumerate(walked + future, 1):
                page = wiz.page(pid)
                title = (page.title() if page is not None else "") or f"Step {n}"
                item = QtWidgets.QListWidgetItem(f"{n}. {title}")
                item.setData(Qt.ItemDataRole.UserRole, pid)
                if pid == cur:
                    f = item.font()
                    f.setBold(True)
                    item.setFont(f)
                    item.setToolTip("You are here")
                elif pid in walked:
                    item.setToolTip("Go back to this step")
                elif self.can_go_forward(pid, future):
                    item.setToolTip("Go forward to this step (you have been on it "
                                    "before); each step on the way is checked as Next "
                                    "checks it")
                else:
                    # still to come: greyed and not clickable until Next reaches it
                    item.setFlags(item.flags() & ~Qt.ItemFlag.ItemIsEnabled
                                  & ~Qt.ItemFlag.ItemIsSelectable)
                    item.setToolTip("Still to come: Next gets you here")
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

    # ── going forward (only to a step reached before) ───────────────────────────
    def go_forward(self, pid: int) -> bool:
        """Walk forward to step ``pid`` by pressing Next page by page. False when the
        step may not be walked to (see can_go_forward), or when a page on the way
        refuses its Next (the walk stops there, on that page, with its own message) or
        the route changes under the walk."""
        wiz = self._wiz
        future = self.future_ids()
        if not self.can_go_forward(pid, future):
            return False
        for want in future[:future.index(pid) + 1]:
            before = wiz.currentId()
            wiz.next()
            now = wiz.currentId()
            if now == before:
                return False                    # the page refused: it says why itself
            if now != want:
                return now == pid               # the route changed under the walk
        return wiz.currentId() == pid

    def _on_item(self, item) -> None:
        try:
            if not (item.flags() & Qt.ItemFlag.ItemIsEnabled):
                return
            pid = item.data(Qt.ItemDataRole.UserRole)
            if pid is None:
                return
            pid = int(pid)
            if pid in self.step_ids():
                self.go_to(pid)
            else:
                self.go_forward(pid)
        except Exception:
            _log("go_to")


def _log(where: str) -> None:
    print(f"step_nav: swallowed exception in {where}", file=sys.stderr)
    traceback.print_exc(file=sys.stderr)
