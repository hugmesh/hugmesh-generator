"""Small form-building helpers shared by every wizard page (build + go-live flows).

Kept in their own module (not __init__) so page modules can import them without
touching the package registry — and re-exported from gui.wizard for golive.py's
established ``from ..wizard import _file_picker, _row`` import.
"""
from __future__ import annotations

import weakref

from ..qt import Qt, QtCore, QtWidgets
from ...core.device_catalog import STATUS_BADGE_TEXT
from ..styles import muted


class NoWheelComboBox(QtWidgets.QComboBox):
    """A QComboBox that IGNORES wheel events unless it has focus — mandatory for any
    combo embedded in a scrollable view (setItemWidget in a tree/table, a combo
    inside a scroll area).

    Qt's default combo (focusPolicy=WheelFocus) EATS wheel events and changes the
    selection whenever the cursor passes over it mid-scroll. In a scrolling table of
    embedded combos that is silent data corruption: wave-1 forensics on issue #46
    found the only board=rpi4 image ever recorded (rpi5-desktop.rpi5, session
    20260815-154029-05f5d2) in a fleet with no Pi 4 hardware, every sibling row at
    its default — rpi4 is exactly ONE wheel notch below the rpi5 default in the
    worklist board combo, and the flip re-keyed that image's binpkg pool to
    snap-build-pi4 (0% reuse from the populated pi5 pool). The same silent flip on
    the encrypt_root combo would toggle a node's disk encryption.

    A DELIBERATE wheel edit still works: click the combo (focusing it), then
    scroll. An unfocused combo ignores the event, so the container scrolls instead
    — the standard fix for the combo-in-scroll-area trap.
    """

    def __init__(self, *args) -> None:
        super().__init__(*args)
        # StrongFocus = click/tab focus WITHOUT wheel-grabs-focus (the default
        # WheelFocus lets the first stray scroll both focus AND edit the combo).
        self.setFocusPolicy(Qt.FocusPolicy.StrongFocus)

    def wheelEvent(self, event) -> None:  # noqa: N802 (Qt naming)
        if self.hasFocus():
            super().wheelEvent(event)
        else:
            event.ignore()   # propagate: the scroll belongs to the view, not the value


#: Every live Collapsible. FoldBar asks THIS, not Qt's child list: enumerating
#: ``children()``/``findChildren()`` makes Shiboken wrap every child, and a child that is
#: half destroyed (a finished scan thread being deleted) aborts the interpreter, which is
#: how the CI qt shards died. Weak, so a collected section simply drops out.
_LIVE_SECTIONS: "weakref.WeakSet" = weakref.WeakSet()


class Collapsible(QtWidgets.QWidget):
    """A titled section whose CONTENT can be collapsed to just its header row.

    A long page (NetworkPage) reads as a flat wall of group-boxes; wrapping each in
    one of these lets the operator fold the parts they are not editing. Adopt it on
    other long pages by wrapping their existing container — it is deliberately a
    WRAPPER, so no page has to restructure its layout to use it.

    Deliberately NOT a checkable QGroupBox (the obvious idiom): unchecking one
    DISABLES its children, which in this wizard means greying — the exact signal
    ``_gating.gate_widgets`` uses for "your platform cannot do this". A collapsed
    section would then be indistinguishable from a platform-gated one. This toggles
    ``setVisible`` on a content container instead, so enabled-ness is never touched.

    Collapsing is PRESENTATION ONLY and cannot change emission. Two independent
    reasons, both structural rather than a convention to remember:

    * validatePage()/collect_all() read widget VALUES (isChecked/text), which a
      hidden widget keeps intact; and
    * ``_gating.clear_unsupported`` keys on ``platform_supports(field, platform)``
      — the capability table — never on widget visibility.

    Collapsing also cannot leak a gate-HIDDEN child back into view: the gates drive
    setVisible on the children themselves, and Qt tracks the explicit hidden flag
    per widget, so expanding this container does not resurrect a child the gate hid
    (and re-gating a child visible while collapsed does not show it).
    """

    def __init__(self, title: str, content: QtWidgets.QWidget, expanded: bool = True,
                 parent=None):
        super().__init__(parent)
        _LIVE_SECTIONS.add(self)
        self.content = content
        self.toggle = QtWidgets.QToolButton()
        self.toggle.setCheckable(True)
        self.toggle.setChecked(expanded)
        # Escape '&': QToolButton is a QAbstractButton, so an ampersand in its text is
        # eaten as a MNEMONIC — "Identity & domain" renders as "Identity _domain" with
        # the d underlined. Section titles are prose, never accelerators.
        self.toggle.setText(title.replace("&", "&&"))
        self.toggle.setToolButtonStyle(Qt.ToolButtonStyle.ToolButtonTextBesideIcon)
        self.toggle.setArrowType(Qt.ArrowType.DownArrow if expanded
                                 else Qt.ArrowType.RightArrow)
        self.toggle.setAutoRaise(True)
        self.toggle.setStyleSheet("QToolButton { border: none; font-weight: bold; }")
        self.toggle.toggled.connect(self.set_expanded)
        # `clicked` fires ONLY on real user interaction, where `toggled` also fires on
        # every programmatic setChecked — so this is what distinguishes "the operator
        # opened this" from "the page folded it". See set_default_expanded().
        self._touched_by_user = False
        self.toggle.clicked.connect(self._mark_touched)

        lay = QtWidgets.QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.setSpacing(0)
        lay.addWidget(self.toggle)
        lay.addWidget(content)
        content.setVisible(expanded)

    def set_expanded(self, on: bool) -> None:
        """Expand/collapse the content. Visibility only — never setEnabled (see class
        docstring: enabled-ness is the platform gate's signal, not ours)."""
        on = bool(on)
        if self.toggle.isChecked() != on:
            self.toggle.setChecked(on)      # keep the header in sync on a programmatic call
        self.toggle.setArrowType(Qt.ArrowType.DownArrow if on else Qt.ArrowType.RightArrow)
        self.content.setVisible(on)

    def _mark_touched(self, _checked: bool) -> None:
        self._touched_by_user = True

    def set_default_expanded(self, on: bool) -> None:
        """Apply a page's COMPUTED default fold state — unless the operator has already
        folded this section by hand, in which case their choice wins for the session.

        A page re-derives its default fold state from the config on every visit (so a
        change made on an earlier page can still open the section that shows it). Doing
        that unconditionally would also throw away a manual expansion every time the
        operator stepped Next/Back over the page. Keying on ``clicked`` splits the two:
        a section the operator has never touched keeps tracking the config; one they
        have touched stops being re-folded underneath them."""
        if self._touched_by_user:
            return
        self.set_expanded(on)

    def is_expanded(self) -> bool:
        return self.toggle.isChecked()

    def title(self) -> str:
        """The section title as given (the display text is '&'-escaped, see __init__)."""
        return self.toggle.text().replace("&&", "&")


def collapsible(title: str, content: QtWidgets.QWidget, expanded: bool = True):
    """Wrap ``content`` in a collapsible titled section. See :class:`Collapsible`."""
    return Collapsible(title, content, expanded)


class _FollowGate(QtWidgets.QWidget):
    """Keeps a fold header and the group box it wraps showing or hiding TOGETHER when a
    page gates the box (``box.setVisible(False)`` for a board the operator did not pick).

    Without this a gated box would vanish and leave its empty header behind. It reads the
    box's EXPLICIT hidden flag (``isHidden``), which a page's gate sets and the fold does
    not: folding hides the holder around the box, never the box, so a fold can never be
    mistaken for a gate."""

    def __init__(self, section, box):
        super().__init__(section)
        self.setVisible(False)                 # a bookkeeping object, never drawn
        self._section, self._box = section, box
        box.installEventFilter(self)
        self._sync()

    def _sync(self):
        self._section.setVisible(not self._box.isHidden())

    def eventFilter(self, obj, event):
        # Never raise out of an event filter: under PyQt6 an exception in a Qt virtual
        # aborts the process, and this object can outlive its Python state during
        # garbage collection while the filter is still installed on the box.
        try:
            if obj is self._box and event.type() in (
                    QtCore.QEvent.Type.Show, QtCore.QEvent.Type.Hide,
                    QtCore.QEvent.Type.ShowToParent, QtCore.QEvent.Type.HideToParent):
                self._sync()
        except (AttributeError, RuntimeError):
            pass
        return False


def fold_into(layout, box: QtWidgets.QGroupBox, expanded: bool = True) -> Collapsible:
    """Add the group box ``box`` to ``layout`` as a section the operator can fold.

    The drop-in for ``layout.addWidget(box)`` on a page that stacks many boxes: the box's
    title becomes the fold header and the box itself, with every control in it, stays
    exactly as the page built it, so the page keeps its references, its tab order and its
    gating (see :class:`_FollowGate`). Folding is presentation only: the values of a
    folded section are still read and emitted (see :class:`Collapsible`)."""
    title = box.title()
    holder = QtWidgets.QWidget()
    hl = QtWidgets.QVBoxLayout(holder)
    hl.setContentsMargins(0, 0, 0, 0)
    hl.addWidget(box)
    box.setTitle("")
    section = Collapsible(title, holder, expanded)
    layout.addWidget(section)
    section._follow = _FollowGate(section, box)
    section.box = box
    box.fold_section = section        # the title now lives on the header: box.fold_section.title()
    return section


class FoldBar(QtWidgets.QWidget):
    """"Collapse all / Expand all" for a page of foldable sections.

    Placed by ``_scroll.scrollable`` at the top of every scrolling page and shown only
    while the page has two or more visible sections to fold, so a page with none (or one)
    is unchanged. Operates on the sections as they are at click time, so sections a page
    adds or gates later are covered without registering them."""

    def __init__(self, scope: QtWidgets.QWidget, parent=None):
        super().__init__(parent)
        self._scope = scope
        lay = QtWidgets.QHBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        lay.addStretch(1)
        self.collapse_btn = QtWidgets.QToolButton()
        self.collapse_btn.setText("Collapse all")
        self.expand_btn = QtWidgets.QToolButton()
        self.expand_btn.setText("Expand all")
        for b in (self.collapse_btn, self.expand_btn):
            b.setAutoRaise(True)
            b.setToolTip("Fold or unfold every section on this page. Folding hides a "
                         "section's controls; their values are kept and still used.")
            lay.addWidget(b)
        self.collapse_btn.setAccessibleName("Collapse all sections on this page")
        self.expand_btn.setAccessibleName("Expand all sections on this page")
        self.collapse_btn.clicked.connect(lambda: self.fold_all(False))
        self.expand_btn.clicked.connect(lambda: self.fold_all(True))
        self.setVisible(False)
        self._scope.installEventFilter(self)
        self._scope.destroyed.connect(self._scope_gone)

    def _scope_gone(self, *_args) -> None:
        self._scope = None

    def sections(self) -> list:
        if self._scope is None:
            return []
        out = []
        scope = self._scope
        for c in list(_LIVE_SECTIONS):
            try:
                if (not c.isHidden() and c.parentWidget() is not None
                        and scope.isAncestorOf(c)):
                    out.append(c)
            except RuntimeError:                 # its C++ object is already gone
                continue
        return out

    def fold_all(self, expanded: bool) -> None:
        for c in self.sections():
            c.set_expanded(expanded)

    def refresh(self) -> None:
        want = len(self.sections()) >= 2
        if want != self.isVisibleTo(self.parentWidget()):
            self.setVisible(want)

    def eventFilter(self, obj, event):
        # See _FollowGate.eventFilter: this must never raise (PyQt6 aborts on it).
        try:
            if obj is self._scope and event.type() in (QtCore.QEvent.Type.LayoutRequest,
                                                       QtCore.QEvent.Type.Show,
                                                       QtCore.QEvent.Type.ChildAdded):
                QtCore.QTimer.singleShot(0, self._refresh_safely)
        except (AttributeError, RuntimeError):
            pass
        return False

    def _refresh_safely(self) -> None:
        try:
            self.refresh()
        except (AttributeError, RuntimeError):   # the page was destroyed first
            pass


#: What a terminal page's final button is called when pressing it does NOTHING but
#: close the window. Operator report, 2026-08-21: "if all the finish button does is
#: exit then just label it exit."
#:
#: "Exit" rather than "Close": the operator's own word, and it is the one that stays
#: distinct from the Cancel sitting beside it. "Close" and "Cancel" are near-synonyms
#: in the same visual rank, so a reader has to guess which one discards something —
#: "Exit" reads as "leave the Studio", which is exactly what the button does.
EXIT_BUTTON_TEXT = "Exit"


def label_finish_as_exit(page) -> None:
    """Relabel THIS page's Finish button "Exit" — for a terminal page whose Finish
    performs no build, no apply, no write, and no state commit.

    PAGE-level, not wizard-level, deliberately. ``QWizard.setButtonText`` is one text
    for the whole flow, and this wizard has BOTH kinds of final page: the ones this
    helper is for, and pages where the final button really does something (see
    ``gui/pages/idp_provider.py``, whose Finish is what writes the provider endpoints
    back into ``cfg``). ``QWizardPage.setButtonText`` is the Qt-native per-page
    override — Qt's ``updateButtonTexts()`` prefers the CURRENT page's custom text
    over the wizard's — so each page carries its own honest label and a page that
    says nothing keeps the default "&Finish".

    Safe on a CONDITIONALLY final page (``QemuPage``: terminal only on the "test
    images that already exist" arm). Qt hides the Finish button outright on a page
    that is not final, so the text simply goes unrendered on the other arm.
    """
    page.setButtonText(QtWidgets.QWizard.WizardButton.FinishButton, EXIT_BUTTON_TEXT)


def page_intro(text: str) -> QtWidgets.QLabel:
    """The muted, word-wrapped explanation at the top of a step's body.

    The wizard header shows TWO lines of subtitle and clips the rest mid-sentence, with
    no ellipsis, scroll bar or tooltip: Qt's ModernStyle header is sized for exactly
    two (QWizardHeader::setup). So a step's subtitle stays one or two short sentences,
    and what else it has to say goes here, in the body, which wraps and scrolls
    (GUI-14 — tests/test_wizard.py measures every subtitle in the real header)."""
    lab = QtWidgets.QLabel(text)
    lab.setWordWrap(True)
    lab.setStyleSheet(muted())
    return lab


def _row(label, widget):
    w = QtWidgets.QWidget()
    h = QtWidgets.QHBoxLayout(w)
    h.setContentsMargins(0, 0, 0, 0)
    lab = QtWidgets.QLabel(label)
    lab.setMinimumWidth(150)
    # Accessibility, wired from the one choke point every form row goes through (146×):
    # the label BUDDIES its field, and the field carries the label as its accessible
    # name, so a screen reader can announce "Hostname, edit" instead of a bare edit box.
    # Pure a11y metadata — no visual change, no effect on layout or emission.
    lab.setBuddy(widget)
    widget.setAccessibleName(label)
    h.addWidget(lab)
    h.addWidget(widget, 1)
    return w


# Device-catalog status badges (shared by RolePage's device browser and the mesh
# WorklistPage group rows): (badge text, color). SUPPORTED carries no badge —
# buildability is the default claim; the non-default statuses must be explicit (#351).
# The badge WORDS are core.device_catalog.STATUS_BADGE_TEXT (the TUI and the CLI print
# the same ones); only the colour is a GUI decision.
_STATUS_BADGES = {
    "supported": (STATUS_BADGE_TEXT["supported"], ""),
    "experimental": (STATUS_BADGE_TEXT["experimental"], "#a65d00"),
    "unsupported": (STATUS_BADGE_TEXT["unsupported"], "#777777"),
}


def add_refused_items(combo, refused) -> None:
    """Append each REFUSED choice to ``combo`` greyed out, with its reason.

    ``refused`` maps a value to the reason it is not offered. The item is listed so
    the reader learns the option exists and why it is unavailable, but it cannot be
    picked, because picking it would only buy a build that exits non-zero."""
    for value, reason in refused.items():
        combo.addItem(f"{value} (not offered)", value)
        idx = combo.count() - 1
        item = combo.model().item(idx)
        item.setEnabled(False)
        item.setToolTip(reason)


def offered_index(combo, value) -> int:
    """The index of ``value`` in ``combo`` when it is an ENABLED item, else 0.

    A saved config may name a choice that is no longer offered (one shown greyed by
    add_refused_items). Restoring it would select the greyed row and emit it, so it
    falls back to the first entry, the builder default, instead."""
    i = combo.findData(value)
    if i < 0:
        return 0
    item = combo.model().item(i)
    if item is not None and not item.isEnabled():
        return 0
    return i


def status_badge(status):
    """(badge text, css color) for a device-catalog status."""
    return _STATUS_BADGES[status]


def _file_picker(parent, line_edit, caption, file_filter="All files (*)", directory=False):
    def pick():
        if directory:
            p = QtWidgets.QFileDialog.getExistingDirectory(parent, caption)
        else:
            p, _ = QtWidgets.QFileDialog.getOpenFileName(parent, caption, "", file_filter)
        if p:
            line_edit.setText(p)
    btn = QtWidgets.QPushButton("Browse…")
    btn.clicked.connect(pick)
    return btn


# ── tri-state checkbox helpers ────────────────────────────────────────────────────────
# These used to live on NetworkPage, which is where the 3-state idiom was introduced (G34)
# and where every consumer was. That page has none left — the operator's asks 1/4 turned
# every service box two-state with a definite default — so they moved HERE rather than
# lingering in a module whose whole point is now that it does not do this. The SOLE
# remaining consumer is RolePage's `sunshine` box, which is a different page and a
# different lane; it keeps the third state until someone makes the same call for it.
def _tri_state(value):
    """config tri-state value ('', 'on', 'off', or a back-compat bool) -> CheckState."""
    if value is True or value == "on":
        return Qt.CheckState.Checked
    if value == "off":
        return Qt.CheckState.Unchecked
    return Qt.CheckState.PartiallyChecked


def _tri_value(box):
    """CheckState -> config tri-state value (True / 'off' / False-as-default)."""
    s = box.checkState()
    if s == Qt.CheckState.Checked:
        return True
    if s == Qt.CheckState.Unchecked:
        return "off"
    return False


def own_probe(owner, attr: str, thread):
    """Hold a background QThread on ``owner.<attr>`` so it is neither GC'd nor LEAKED.

    Both halves matter, and getting one right without the other is how this went wrong:

    * A QThread whose last PYTHON reference is dropped is garbage-collected mid-run and
      takes its running thread with it — which is why these probes are held on the page
      at all rather than in a local.
    * But holding them with ``parent=page`` and then rebinding the attribute for the
      next probe leaks every previous one: dropping the Python reference does NOT
      destroy the C++ object, because Qt's parent owns it. Measured on the local-mesh
      page: **50 QThread children accumulated after 50 verb cycles**, unbounded over a
      session, since the e2e gate re-probes on every verb start, every verb end and
      every page entry.

      The leak's real cost is not memory. These probes are parented to the page, and a
      probe still running when its page is destroyed takes the Studio down with a Qt
      qFatal — so every stranded thread widens that window.

    So: ``finished`` both schedules the C++ deletion and CLEARS the attribute. Clearing
    is what keeps the ``isRunning()`` in-flight guards correct — a rebound-but-deleted
    wrapper would raise RuntimeError from inside a Qt slot, which on PyQt6 aborts the
    process rather than raising into Python.

    THIRD, and the reason the parent is dropped below: a QThread that is a CHILD of the
    page is destroyed BY the page. ``~QWidget`` runs ``deleteChildren()`` inside its own
    body — before ``~QObject`` gets as far as emitting ``destroyed`` — so there is no
    hook a page can use to drain its probes first, and a probe still running at that
    moment hits ``QThread: Destroyed while thread is still running``, a qFatal that
    takes the whole process down. The window is not just the probe's own work: an
    already-returned ``run()`` still reports ``isRunning()`` until the OS thread exits,
    and pages are dropped by garbage collection at moments no code chooses. Measured on
    2026-09-04: four test files aborted mid-file this way, losing every result after the
    page they happened to drop, and making the probes non-shelling did NOT close it —
    the bare start/exit race was enough.

    So the thread is un-parented and held in ``_IN_FLIGHT`` for exactly as long as it
    runs. That is the only arrangement that satisfies both of the bullets above at once:
    nothing in Qt's object tree can destroy it early, and the module keeps the strong
    PYTHON reference the first bullet requires, so it cannot be garbage-collected
    mid-run either. Re-parenting onto the QApplication was tried first and is NOT
    equivalent — a suite whose ``qt_app`` fixture holds the only reference to the
    application lets Qt collect it between tests, which destroys its children and
    reproduces the same qFatal one level up (measured on
    ``tests/test_pages_e2e_environment.py``).

    ``finished`` then releases all three holds: the registry entry, the attribute, and
    the C++ object. A probe that outlives its page finishes into nothing — PyQt
    auto-disconnects ``result`` when its receiving QObject is destroyed, and
    ``_release`` is written to survive a dead owner, since a plain closure has no
    receiver for Qt to disconnect on our behalf.
    """
    setattr(owner, attr, thread)
    thread.setParent(None)
    _IN_FLIGHT.add(thread)

    def _release():
        _IN_FLIGHT.discard(thread)
        try:
            if getattr(owner, attr, None) is thread:
                setattr(owner, attr, None)
        except RuntimeError:            # the owner's C++ object went first
            pass

    thread.finished.connect(_release)
    thread.finished.connect(thread.deleteLater)
    return thread


#: Probe threads own_probe is currently holding alive. A strong reference on purpose
#: (see own_probe's third bullet); entries leave on ``finished``, never on a timer.
_IN_FLIGHT: set = set()


def in_flight_probes() -> tuple:
    """Every probe own_probe is still holding — the only enumeration of them there is,
    now that they are parented to nothing. ``tests/conftest.py`` drains these before the
    interpreter exits, since a thread still running when its wrapper is finally
    collected is the same qFatal by another route."""
    return tuple(_IN_FLIGHT)


def cancel_in_flight_probes() -> int:
    """Ask every held probe that CAN be stopped to stop; returns how many were asked.

    A probe opts in by having a ``cancel()`` method (the local-mesh status probes kill
    their docker calls through ``core.probe_cancel``, #602); every other thread is left
    to finish, as before. Wired to ``QApplication.aboutToQuit``, so a real exit is not
    held up by a docker daemon that stopped answering. Never raises: it runs during
    teardown, where an escaping exception aborts the process under PyQt6.
    """
    n = 0
    for t in tuple(_IN_FLIGHT):
        cancel = getattr(t, "cancel", None)
        if not callable(cancel):
            continue
        try:
            cancel()
            n += 1
        except Exception:                       # noqa: BLE001 — teardown never raises
            pass
    return n


def hold_thread(thread):
    """Keep a background QThread alive for exactly as long as it RUNS, and nothing else.

    ``own_probe``'s first bullet without its second: a worker whose last Python
    reference goes away mid-run is garbage-collected and takes its running thread with
    it — ``QThread: Destroyed while thread is still running``, a qFatal. Use this for a
    worker the page must keep NAMED after it finishes (``progress.py`` reads
    ``self.worker`` post-run), where own_probe's attribute-clearing would be wrong.

    Measured 2026-09-04: ``tests/test_pages_progress.py`` aborted on 1 of 3 runs with
    the page's ``_WorklistWorker`` still inside ``_generate_keys`` when the test that
    built the page ended — and on 3 of 3 once the page's OTHER probes stopped shelling
    out under pytest, because finishing the rest of the test sooner only widens the
    window. The hold is released by ``finished``, so nothing is kept a moment longer
    than the thread runs.
    """
    _IN_FLIGHT.add(thread)
    thread.finished.connect(lambda: _IN_FLIGHT.discard(thread))
    return thread


def probe_running(owner, attr: str) -> bool:
    """Is the probe on ``owner.<attr>`` still in flight?

    Guarded: ``own_probe`` clears the attribute on finish, but a page torn down between
    the two can still leave a wrapper whose C++ object is gone, and ``isRunning()`` on
    that raises RuntimeError — inside a Qt slot, that aborts the Studio.
    """
    probe = getattr(owner, attr, None)
    if probe is None:
        return False
    try:
        return bool(probe.isRunning())
    except RuntimeError:
        return False
