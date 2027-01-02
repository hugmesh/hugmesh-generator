"""MeshMonitorWidget — the running-mesh table: every pod and container, its in-mesh and
external addresses, an Open button ONLY where the browser may safely go, and — where
the mounting page asks for it — a Replicas control that scales the workload behind the
row.

This is the CONTENT widget of a ``collapsible(...)`` section, so it is the thing that
gets greyed: the page wraps it (collapsed by default) and drives ``setEnabled`` on it
from ONE place. On the local-mesh page that place is ``LocalMeshPage._sync_monitor_gate``;
on the two emulation pages it is :class:`MeshMonitorSection` below, which owns the same
tri-state gate plus the probe, the timer and the scale worker so that neither emulation
page grows its own copy of them.

The widget itself performs no I/O and starts no thread. It renders a
``core.mesh_monitor.MonitorSnapshot`` and emits what the operator pressed.

TWO RENDERING RULES that a timed repaint makes essential:

* Cells are written with ``set_cell`` (``_emulation_common``), which REUSES the item, so
  a 10 s repaint keeps the selection and the scroll anchor under the cursor. Rows are
  keyed ``lane/namespace/name`` and sorted, so a repaint never reorders them either.
* THE WIDGET/ITEM MUTUAL-EXCLUSION RULE for the Open and Replicas columns. A cell
  carries EITHER a widget (``setCellWidget``) OR an item (a dash whose tooltip says why
  there is no door / no scalable workload). A row that GAINS one across refreshes must
  have its item taken out before the widget goes in, and one that LOSES it must have the
  widget removed before the dash is written — otherwise a stale button sits beside a
  stale dash. Widgets are cached per row key and only recreated when that row's answer
  changed.

SCALING IS OPT-IN, AND THAT IS THE COMPATIBILITY CONTRACT (2026-09-09, issue #336).
``scaling=False`` is the default and produces the SAME six-column table the local-mesh
page has always mounted — same header tuple, same column indices, same signals, no
Replicas column and no per-row scale widget. The Replicas column is appended LAST rather
than inserted, so ``_MON_COL_OPEN`` and its neighbours keep their values for every caller
and every test. ``localmesh.py`` needed no change for any of this, and
``test_localmesh_monitor`` PINS that: flip the default and it fails.

The one thing a non-scaling mount did gain is ``scale_status`` — an empty, hidden
QLabel that carries INLINE refusals (the no-modals rule). It exists on both mounts
because the refusal it carries is not only about scaling: a door this widget declines
to open had nowhere to say so on a non-scaling mount, and a refusal that goes nowhere
is the same failure as a control that does nothing. Hidden with empty text it occupies
no layout, which is what keeps the local-mesh page's rendering unchanged.

WHAT THE OPERATOR'S OWN SCREEN STILL DOES NOT HAVE (read this before wiring it).
Umbrella #333 item 4 asks for scaling on the generate-mesh/docker-config screen too.
That screen is ``localmesh.py``, which #336 explicitly forbade this lane from editing,
so it still mounts ``MeshMonitorWidget(self)`` — six columns, no Replicas. Turning it on
is NOT a one-kwarg change: ``scale_requested`` is a signal, and the only thing that runs
it off-thread is :class:`MeshMonitorSection` below. Passing ``scaling=True`` alone would
ship a Replicas column whose Apply emits into no receiver. So ``_apply`` REFUSES, inline
and by name, when nothing is connected — a control that cannot work says so instead of
looking like it worked. Whoever wires localmesh must connect ``scale_requested`` to an
off-thread worker with a busy guard (copy ``MeshMonitorSection._scale``), or mount the
Section instead of the bare widget.

THE ROW IS NOT THE THING THAT SCALES. A row is one pod or one container — an instance.
The control drives the pod's Deployment/StatefulSet or the container's compose service
(``core.mesh_monitor.ScaleTarget``), and a row whose controller cannot be scaled — a
DaemonSet's pod, a Job's, a static control-plane pod — shows a dash carrying that
sentence instead of a control that would silently revert.

WHY THE BUTTONS CAPTURE THE ROW KEY, NEVER THE ROW INDEX. Rows are re-sorted on every
repaint and the key set changes as pods come and go; a lambda holding ``r`` would, after
one pod appeared above it, scale a different workload than the one the operator is
looking at. Every handler here closes over ``u.key``.

Colours come from progress.py's ``_STATUS_GLYPH`` palette — never a second catalogue
(that module's own rule): a green row here means what a green stage means there.

The HSTS ban is enforced HERE too (``unsafe_door_reason``), not only in core: a Door
whose URL the ban refuses is rendered as a blocked dash carrying the reason, so no
code path can put a pinnable hostname behind a button.
"""
from __future__ import annotations

import time

from ..qt import Qt, QtCore, QtGui, QtWidgets, Signal
from ..flow_layout import flow_box
from ...core import flatpak_host, mesh_controls, mesh_monitor
from ...core.mesh_monitor import MonitorSnapshot, unsafe_door_reason
from ._emulation_common import ReplicaStrip, make_table, set_cell
from ._onion_renew_row import OnionRenewRow
from ._widgets import collapsible, own_probe, probe_running
from .progress import _STATUS_GLYPH


def has_receiver(obj, signal) -> bool:
    """True when something is connected to ``signal`` on ``obj``, under either binding.

    PyQt6's ``QObject.receivers`` takes the bound signal. PySide6's takes only the
    ``SIGNAL()`` string and raises TypeError for a SignalInstance, so there the probe is
    ``isSignalConnected`` on the signal's QMetaMethod (PyQt6 has no
    ``QMetaMethod.fromSignal``, PySide6 has). Before this both bindings went through
    ``receivers`` and PySide6, the binding every Studio package ships, fell into the
    fail-open branch, so the "not wired" refusal below was never shown.

    Fail-OPEN if neither probe answers: a guard that blocks a real scale would be worse
    than the bug it guards."""
    try:
        return obj.receivers(signal) > 0
    except TypeError:
        pass
    except Exception:                          # noqa: BLE001 — binding difference only
        return True
    try:
        return bool(obj.isSignalConnected(QtCore.QMetaMethod.fromSignal(signal)))
    except Exception:                          # noqa: BLE001 — binding difference only
        return True

# Symbolic column indices only (this page's own rule) — a test names the column it
# reads, and inserting one stays a one-line change. _MON_COL_SCALE is APPENDED: it
# exists only on a scaling mount, and appending is what keeps every index before it
# identical for the non-scaling one.
#
# _MON_COL_DOMAIN (2026-10-21, pod controls per domain) is INSERTED at 1, right of the
# name it qualifies: every index after it moved by one, which every caller and test
# reads through these names. The domain is read in core (mesh_monitor: a label, an
# onion key directory, or the Studio's own per-domain choice) — never from a name.
(_MON_COL_NAME, _MON_COL_DOMAIN, _MON_COL_LANE, _MON_COL_STATE, _MON_COL_K8S,
 _MON_COL_EXT, _MON_COL_OPEN) = range(7)
_MON_COL_SCALE = 7
_MON_HEADERS = ("Pod / container", "Domain", "Lane", "State",
                "Kubernetes / compose address", "External address", "Open")
_MON_HEADERS_SCALING = _MON_HEADERS + ("Replicas",)

_DASH = "—"
_GREY = "#888888"

#: The Replicas column's header tooltip — the one place that says what "now" counts and
#: what Apply actually runs, because both are easy to assume wrongly.
_SCALE_HEADER_TIP = (
    "How many instances of this row's WORKLOAD this snapshot is showing, and what to "
    "ask for. − and + move the target; Apply runs it. Kubernetes rows run `kubectl "
    "scale <deployment|statefulset>/<name> -n <namespace> --replicas=N` — which writes "
    "the spec and returns, so the table's count catches up on the next refresh. "
    "Compose rows run `docker compose -p hugmesh-local up -d --no-deps --no-recreate "
    "--scale <service>=N <service>`, which starts or stops the containers before it "
    "returns and leaves every other service alone. Both run off the GUI thread; one at "
    "a time.")

_SCALE_APPLY_TIP = ("Run the scale now. Enabled only when the target differs from what "
                    "is running and nothing else is scaling.")
_SCALE_MINUS_TIP = "One fewer. 0 stops the workload without deleting it."
_SCALE_PLUS_TIP = ("One more, up to {ceiling} — a mis-click guard, not a limit of the "
                   "lane. Ask for more with kubectl or compose directly.")

# The four view-door tooltips, named once so set_view_session can write BOTH buttons
# in BOTH of its branches (see the note there).
_VIEW_UP_TIP = (
    "Run `make view` in the background: serves the kind front doors as HTTPS on "
    "127.0.0.1:90xx under this machine's loopback-only CA, so the browser never "
    "meets the ingress's fake certificate or its HSTS pin. Binds loopback ports "
    "on this machine — one press, never automatic. Run `make view-trust` once "
    "per machine or the browser still warns.")
#: `{which}` = "the kind lane's doors" / "its lane's doors" (see set_view_session).
#: It names the LANE because the session can outlive what it served: a kind-lane
#: session left running after the cluster was deleted still holds the ports while
#: the compose mesh runs beside it — and compose rows never go through it.
_VIEW_UP_LIVE_TIP = ("A `make view` session is already serving {which} on 127.0.0.1. "
                     "A kind row's Open button goes through it; compose rows open "
                     "their published ports directly and do not need it. Press "
                     "'Stop the browser door' first to serve another lane.")
_VIEW_DOWN_TIP = ("`make view-stop`: stop the background view session and sweep its "
                  "port-forwards.")
_VIEW_DOWN_IDLE_TIP = "No `make view` session is running."

# The kind lane's stop, and its undo (#356, decision 44 = a). Both tooltips say what
# the verb keeps, because the neighbouring `Delete DevOps lane` on the bring-up page
# is the one that destroys and the two must never be confused.
_HALT_TIP = (
    "`make kind-halt`: STOP the Kubernetes lane without deleting it. Suspends "
    "ArgoCD auto-sync and scales the mesh's Deployments and StatefulSets to 0.\n\n"
    "The cluster, its PVCs, its Vault KV and its Casdoor identities are all KEPT — "
    "this is not `Delete DevOps lane`. Resume puts back exactly what it suspends, "
    "and names every Application it froze plus the state each was in.\n\n"
    "coredns, kyverno, the storage provisioner and ArgoCD itself keep running: "
    "scaling any of them to 0 would make Resume impossible.")
_RESUME_TIP = (
    "`make kind-resume`: undo a halt. Restores the exact replica counts it recorded "
    "and re-arms auto-sync on exactly the Applications it suspended — never "
    "'everything', so an Application suspended for some other reason stays "
    "suspended.")
#: Greyed-with-a-REASON, the idiom this widget already uses. Invariant I5 is that
#: Unknown is never "no": a lane whose state could not be established must not offer
#: a control that acts on it — that is the run-ungated-lane.sh exit-5 mistake in GUI
#: form, where a census that errored gets treated as an answer.
_HALT_TIP_UNKNOWN = (
    "The Kubernetes lane's state could not be read, so this is disabled. Unknown is "
    "not 'nothing running' — halting a lane nobody could census is exactly the "
    "mistake this control refuses to make. Press Refresh, or check `kind get "
    "clusters` and your kubeconfig.")
_HALT_TIP_DOWN = ("The Kubernetes lane is not running — there is nothing to halt. "
                  "Start it with `Start DevOps lane` on the bring-up step.")
_RESUME_TIP_UNKNOWN = (
    "The Kubernetes lane's state could not be read, so this is disabled. Press "
    "Refresh, or check `kind get clusters` and your kubeconfig.")
_RESUME_TIP_DOWN = ("The Kubernetes lane is not running, so there is nothing to "
                    "resume into. A halted lane still reads as running — the halt "
                    "keeps the cluster.")
#: The lane IS halted. A halted lane still reads running=True, so without this the
#: Studio offered Halt on an already-halted lane with no way to see that it was
#: halted, and pressing it a second time was a normal operator action.
_HALT_TIP_ALREADY = (
    "This lane is already HALTED — `make kind-halt` left its record on the cluster. "
    "Its workloads are at 0 and ArgoCD auto-sync is suspended on the Applications "
    "the halt recorded.\n\nResume DevOps lane is the one you want. "
    "`make kind-halt-status` prints exactly what was frozen and the state each "
    "Application was in when it froze.")
_RESUME_TIP_NOT_HALTED = (
    "This lane is not halted — there is no `make kind-halt` record on the cluster, "
    "so this control has nothing to put back. It deliberately will NOT re-arm "
    "'everything': an Application suspended for some other reason is not this "
    "control's to touch.")
#: The halt record could not be READ, which is not the same as 'there is none'. Both
#: controls stay offered and say so — kind-halt.sh itself refuses (exit 5) on this
#: state, so the refusal happens where it can be explained properly.
#: Deliberately worded so it shares no phrase with the lane-unknown tooltips above:
#: two different uncertainties on the same button must not read as the same sentence,
#: and a test that cannot tell them apart cannot pin either.
_HALT_STATE_UNKNOWN = (
    "\n\nNOTE: whether a halt record already exists on this cluster could not be "
    "determined. Unknown is not the same as 'there is none' — run "
    "`make kind-halt-status` before pressing this.")


#: The per-domain strip's tooltips. Each says what the verb RUNS and what it never
#: touches, because "stop acme.example" must not read as "stop the mesh".
_DOMAIN_VERB_TIPS = {
    "start": ("Start every stopped container of this domain (its own Casdoor and "
              "database, a service only it chose), databases first: `docker start "
              "<container>`. Shared rows ('All domains') are never touched."),
    "stop": ("Stop every running container of this domain, its database last: `docker "
             "stop <container>`. Every other domain keeps running; shared rows are "
             "never touched. Kind pods refuse this — ArgoCD self-heal would undo it."),
    "restart": ("Restart this domain's containers (`docker restart`), or replace its "
                "kind pods (`kubectl delete pod` — the controller makes a new one, so "
                "ArgoCD has nothing to revert)."),
    "logs": (f"Show the last {mesh_controls.LOG_TAIL} lines of each of this domain's "
             "containers or pods below the table (`docker logs` / `kubectl logs`)."),
}
_DOMAIN_NONE = ("Every row here is shared by all domains, so there is nothing to start "
                "or stop for one domain alone. A domain gets its own rows when it runs "
                "its own Casdoor, when only it chose a service, or when a pod carries "
                "the hugmesh.net/domain label.")
_ONION_OPEN_TIP = "Open {login} in Tor Browser ({cmd})."
_ONION_COPY_TIP = ("Copy {login} to the clipboard, to paste into Tor Browser (a normal "
                   "browser cannot reach a .onion).")


def open_in_tor_browser(url: str) -> str:
    """Hand ``url`` (an onion login address) to Tor Browser, detached. "" when it was
    launched, else the sentence saying why not — shown inline, never in a dialog."""
    argv = mesh_controls.tor_browser_argv(url)
    if not argv:
        return mesh_controls.tor_browser_missing_reason()
    if flatpak_host.in_flatpak():
        # The launcher is the HOST's (shutil.which answers from the host there), and
        # QProcess does not go through the subprocess hook. No --env-fd: a desktop
        # program wants the host session's own environment.
        argv = flatpak_host.host_argv(argv)
    try:
        ok = QtCore.QProcess.startDetached(argv[0], argv[1:])
        if isinstance(ok, tuple):              # PySide/PyQt return (ok, pid)
            ok = ok[0]
    except Exception as exc:                   # noqa: BLE001 — a sentence, not a crash
        return f"Tor Browser could not be started: {type(exc).__name__}: {exc}"
    return "" if ok else f"Tor Browser could not be started ({argv[0]})."


class _ElidedAddress(QtWidgets.QLabel):
    """An address that elides in the middle to the width it is given, never sets it.
    The whole address is the tooltip and is what Copy copies."""

    def __init__(self, text: str, parent=None):
        super().__init__(parent)
        self._full = text
        self.setToolTip(text)
        self.setMinimumWidth(60)
        self.setSizePolicy(QtWidgets.QSizePolicy.Policy.Ignored,
                           QtWidgets.QSizePolicy.Policy.Preferred)
        self._elide()

    def full_text(self) -> str:
        return self._full

    def _elide(self) -> None:
        self.setText(self.fontMetrics().elidedText(
            self._full, Qt.TextElideMode.ElideMiddle, max(10, self.width())))

    def resizeEvent(self, event):              # noqa: N802 — Qt override
        super().resizeEvent(event)
        self._elide()


def _grey_note(text: str) -> QtWidgets.QLabel:
    lbl = QtWidgets.QLabel(text)
    lbl.setWordWrap(True)
    lbl.setStyleSheet("color: gray;")
    return lbl


def _colour(state: str) -> str:
    """progress.py's per-status colour; unknown states fall back to grey."""
    return _STATUS_GLYPH.get(state, _STATUS_GLYPH["queued"])[1]


def _glyph(state: str) -> str:
    return _STATUS_GLYPH.get(state, _STATUS_GLYPH["queued"])[0]


class _HeightGrip(QtWidgets.QFrame):
    """A thin bar that drags its target's minimum height: the monitor sits in a scrolling
    page, so the only way to make it taller is to say how tall it should be."""
    MIN_H = 220

    def __init__(self, target: QtWidgets.QWidget, parent=None):
        super().__init__(parent)
        self._target = target
        self._press_y: int | None = None
        self._press_h = 0
        self.setFixedHeight(4)
        self.setCursor(QtCore.Qt.CursorShape.SizeVerCursor)
        self.setToolTip("Drag to make the table and logs taller or shorter; "
                        "double-click to reset.")
        self.setFrameShape(QtWidgets.QFrame.Shape.HLine)

    def mousePressEvent(self, event):              # noqa: N802 — Qt override
        self._press_y = int(event.globalPosition().y())
        self._press_h = self._target.height()

    def mouseMoveEvent(self, event):               # noqa: N802
        if self._press_y is None:
            return
        dy = int(event.globalPosition().y()) - self._press_y
        self._target.setMinimumHeight(max(self.MIN_H, self._press_h + dy))

    def mouseReleaseEvent(self, event):            # noqa: N802
        self._press_y = None

    def mouseDoubleClickEvent(self, event):        # noqa: N802
        self._target.setMinimumHeight(self.MIN_H)


class MeshMonitorWidget(QtWidgets.QWidget):
    """The table + note + footer. See the module docstring for the rules it keeps."""

    open_requested = Signal(str)          # a door URL — exactly what openUrl gets
    refresh_requested = Signal()
    view_up_requested = Signal()
    view_down_requested = Signal()
    copy_requested = Signal(str)          # the addresses text
    #: (row key, target replicas) — emitted by Apply. The MOUNTING page runs it off the
    #: GUI thread; this widget never shells anything.
    scale_requested = Signal(str, int)
    #: The kind lane's NON-destructive stop and its undo (#356). They live HERE, on the
    #: monitor, because this is the screen that reads BOTH lanes and therefore the
    #: screen an operator is on when they decide to stop something — the bring-up page
    #: cannot even tell them what is running. Like every other control on this widget
    #: they only EMIT; the mounting page owns the shelling.
    halt_requested = Signal()
    resume_requested = Signal()
    #: (domain, verb) — a press on the per-domain strip. Like scale_requested, the
    #: MOUNTING page runs it off the GUI thread; a mount that connected nothing gets
    #: an inline refusal, never a button that silently does nothing.
    domain_action_requested = Signal(str, str)
    #: (row key, verb): ONE row's own Start/Stop/Restart/Logs/Describe/Events.
    unit_action_requested = Signal(str, str)
    #: an onion login address — the mounting page hands it to Tor Browser
    onion_open_requested = Signal(str)

    def __init__(self, parent=None, *, scaling: bool = False):
        super().__init__(parent)
        #: Opt-in, default off — see the compatibility contract in the module docstring.
        self.scaling = bool(scaling)
        lay = QtWidgets.QVBoxLayout(self)
        lay.setContentsMargins(0, 0, 0, 0)
        self.note = _grey_note("Checking what is running…")
        lay.addWidget(self.note)
        # setMinimumHeight is MANDATORY: the page body is a QScrollArea and a child
        # table with no minimum collapses to nothing inside it.
        headers = _MON_HEADERS_SCALING if self.scaling else _MON_HEADERS
        self.table = make_table(headers, min_height=120)
        self.table.setSelectionBehavior(
            QtWidgets.QAbstractItemView.SelectionBehavior.SelectRows)
        self.table.setSelectionMode(
            QtWidgets.QAbstractItemView.SelectionMode.SingleSelection)
        self.table.verticalHeader().setVisible(False)
        self.table.setSortingEnabled(False)       # order is ours: sorted by key
        # Selecting a row that serves one domain points the domain strip at it.
        self.table.itemSelectionChanged.connect(self._follow_selection)
        hdr = self.table.horizontalHeader()
        hdr.setSectionResizeMode(_MON_COL_NAME,
                                 QtWidgets.QHeaderView.ResizeMode.Interactive)
        hdr.setSectionResizeMode(_MON_COL_OPEN,
                                 QtWidgets.QHeaderView.ResizeMode.ResizeToContents)
        if self.scaling:
            hdr.setSectionResizeMode(_MON_COL_SCALE,
                                     QtWidgets.QHeaderView.ResizeMode.ResizeToContents)
            head_item = self.table.horizontalHeaderItem(_MON_COL_SCALE)
            if head_item is not None:
                head_item.setToolTip(_SCALE_HEADER_TIP)
        # The table and the logs share one splitter, and the bar under it drags the whole
        # block taller or shorter: the page body scrolls, so a fixed height was the only
        # height there was.
        self.split = QtWidgets.QSplitter(QtCore.Qt.Orientation.Vertical)
        self.split.setChildrenCollapsible(False)
        # 208, not 220: at the default window size the docked tab must show the domain strip's
        # whole note without scrolling (test_dock_running_mesh_fits), and in the CI fonts 220
        # left its last line 1px below the fold. Six whole rows still fit.
        self.split.setMinimumHeight(208)
        self.split.addWidget(self.table)
        lay.addWidget(self.split, 1)
        self.height_grip = _HeightGrip(self.split)
        lay.addWidget(self.height_grip)
        lay.setSpacing(3)
        # The selected ROW's own actions. The domain strip below acts on a whole domain;
        # this one acts on exactly the row that is highlighted, and says which.
        self.row_box = QtWidgets.QWidget()
        rlay = QtWidgets.QVBoxLayout(self.row_box)
        rlay.setContentsMargins(0, 0, 0, 0)
        rlay.setSpacing(0)
        rrow_w, rrow = flow_box("")
        self.row_label = QtWidgets.QLabel("Selected row: none")
        self.row_label.setToolTip("The buttons beside act on this row only.")
        rrow.addWidget(self.row_label)
        self.row_btns: dict[str, QtWidgets.QPushButton] = {}
        for verb in mesh_monitor.UNIT_VERBS:
            b = QtWidgets.QPushButton(mesh_controls.VERB_WORDS[verb])
            b.clicked.connect(lambda _c=False, v=verb: self._row_clicked(v))
            rrow.addWidget(b)
            self.row_btns[verb] = b
        self.row_copy_btn = QtWidgets.QPushButton("Copy command")
        self.row_copy_btn.setToolTip("Copy the exact kubectl or docker command the "
                                     "Restart button runs for this row.")
        self.row_copy_btn.clicked.connect(self._row_copy_clicked)
        rrow.addWidget(self.row_copy_btn)
        rlay.addWidget(rrow_w)
        # The one-line "why not" lives in the label's tooltip and each button's own
        # tooltip: a second line here costs the docked panel a table row.
        self.row_note = _grey_note("")
        self.row_note.setVisible(False)
        lay.addWidget(self.row_box)
        self._paint_row_buttons()
        # ── per-domain controls (2026-10-21) ──────────────────────────────────────
        self.domain_box = QtWidgets.QWidget()
        dlay = QtWidgets.QVBoxLayout(self.domain_box)
        dlay.setContentsMargins(0, 4, 0, 0)
        drow_w, drow = flow_box("")
        self.domain_label = QtWidgets.QLabel("Domain:")
        drow.addWidget(self.domain_label)
        self.domain_combo = QtWidgets.QComboBox()
        self.domain_combo.setMinimumWidth(180)
        self.domain_combo.setToolTip("The domain the buttons beside act on. Rows "
                                     "serving every domain are labelled 'All "
                                     "domains' and are never touched from here.")
        self.domain_combo.currentIndexChanged.connect(
            lambda _i: self._paint_domain_buttons())
        drow.addWidget(self.domain_combo)
        self.domain_btns: dict[str, QtWidgets.QPushButton] = {}
        for verb in mesh_monitor.CONTROL_VERBS:
            b = QtWidgets.QPushButton(mesh_controls.VERB_WORDS[verb])
            b.clicked.connect(lambda _c=False, v=verb: self._domain_clicked(v))
            drow.addWidget(b)
            self.domain_btns[verb] = b
        self.domain_open_btn = QtWidgets.QPushButton("Open door")
        self.domain_open_btn.setToolTip(
            "Open the selected domain's front door in your browser: the first door among "
            "this domain's rows that can be opened. When none can, the note below says why "
            "(usually: press 'Open the browser door' first).")
        self.domain_open_btn.clicked.connect(self._domain_open_clicked)
        drow.addWidget(self.domain_open_btn)
        dlay.addWidget(drow_w)
        self.domain_note = _grey_note(_DOMAIN_NONE)
        dlay.addWidget(self.domain_note)
        dlay.addStretch(1)
        # The domain strip and the Tor list sit SIDE BY SIDE under the table: stacked,
        # they pushed the table below six rows in the bottom panel's Running mesh tab
        # (2026-10-21 round 2). One row, two halves, on every mount.
        self.controls_row = QtWidgets.QWidget()
        crow = QtWidgets.QHBoxLayout(self.controls_row)
        crow.setContentsMargins(0, 0, 0, 0)
        crow.addWidget(self.domain_box, 1)
        lay.addWidget(self.controls_row)
        # ── every onion, each with its own Open / Copy ───────────────────────────
        self.onion_box = QtWidgets.QWidget()
        olay = QtWidgets.QVBoxLayout(self.onion_box)
        olay.setContentsMargins(0, 4, 0, 0)
        self.onion_title = QtWidgets.QLabel("Tor addresses")
        self.onion_title.setToolTip(
            "Every .onion this mesh publishes: the mesh's own, then one per domain "
            "that has its own Tor front door. A normal browser cannot reach a .onion; "
            "Open hands it to Tor Browser, Copy puts it on the clipboard.")
        olay.addWidget(self.onion_title)
        self.onion_grid_host = QtWidgets.QWidget()
        self.onion_grid = QtWidgets.QGridLayout(self.onion_grid_host)
        self.onion_grid.setContentsMargins(0, 0, 0, 0)
        olay.addWidget(self.onion_grid_host)
        # One inline "make a new address" row, shared by every domain's button: it names
        # the domain it acts on, asks first, then runs the same core.onion_renew the
        # brand screen runs. Hidden until a domain's button is pressed.
        self.onion_renew = OnionRenewRow()
        self.onion_renew.setVisible(False)
        self.onion_renew.renewed.connect(lambda _new: self.refresh_requested.emit())
        olay.addWidget(self.onion_renew)
        olay.addStretch(1)
        self.onion_box.setVisible(False)
        crow.addWidget(self.onion_box, 1)
        #: per onion login address: (open button, copy button) — what tests read
        self._onion_rows: dict[str, tuple[QtWidgets.QPushButton,
                                          QtWidgets.QPushButton]] = {}
        self._onions_shown: tuple = ()
        # ── one domain's logs, inline (no dialog) ─────────────────────────────────
        self.logs_box = QtWidgets.QWidget()
        llay = QtWidgets.QVBoxLayout(self.logs_box)
        llay.setContentsMargins(0, 4, 0, 0)
        lhead_w, lhead = flow_box("")
        self.logs_title = QtWidgets.QLabel("")
        lhead.addWidget(self.logs_title)
        self.logs_hide_btn = QtWidgets.QPushButton("Hide logs")
        self.logs_hide_btn.clicked.connect(lambda: self.logs_box.setVisible(False))
        lhead.addWidget(self.logs_hide_btn)
        llay.addWidget(lhead_w)
        self.logs_view = QtWidgets.QPlainTextEdit()
        self.logs_view.setReadOnly(True)
        self.logs_view.setMinimumHeight(160)
        self.logs_view.setLineWrapMode(QtWidgets.QPlainTextEdit.LineWrapMode.NoWrap)
        llay.addWidget(self.logs_view)
        self.logs_box.setVisible(False)
        self.split.addWidget(self.logs_box)
        self.split.setStretchFactor(0, 3)
        self.split.setStretchFactor(1, 1)
        self._domain_busy = False
        # INLINE status (the no-modals rule): scale progress, scale refusals AND door
        # refusals. Present on BOTH mounts — hidden and empty, so it costs a non-scaling
        # mount no layout, but a refusal on one is no longer swallowed (a non-scaling
        # Section's declined door had nowhere to land before, which is the same bug as
        # a control that does nothing).
        self.scale_status: QtWidgets.QLabel = _grey_note("")
        self.scale_status.setVisible(False)
        lay.addWidget(self.scale_status)
        footer, frow = flow_box("")
        self.refresh_btn = QtWidgets.QPushButton("Refresh")
        self.refresh_btn.setToolTip(
            "Re-read both lanes now (kind: one kubectl round trip; compose: docker "
            "compose ps). Also happens every 10 s while this section is open, and "
            "after every action finishes.")
        self.refresh_btn.clicked.connect(self.refresh_requested.emit)
        frow.addWidget(self.refresh_btn)
        self.view_up_btn = QtWidgets.QPushButton("Open the browser door (`make view`)")
        self.view_up_btn.setToolTip(_VIEW_UP_TIP)
        self.view_up_btn.clicked.connect(self.view_up_requested.emit)
        frow.addWidget(self.view_up_btn)
        self.view_down_btn = QtWidgets.QPushButton("Stop the browser door")
        self.view_down_btn.setToolTip(_VIEW_DOWN_TIP)
        self.view_down_btn.clicked.connect(self.view_down_requested.emit)
        frow.addWidget(self.view_down_btn)
        self.copy_btn = QtWidgets.QPushButton("Copy all addresses")
        self.copy_btn.setToolTip("Copy every row's addresses (one line per unit) to "
                                 "the clipboard.")
        self.copy_btn.clicked.connect(self._copy_clicked)
        frow.addWidget(self.copy_btn)
        # The kind lane's stop. NO ellipsis and no modal: it is not destructive.
        self.halt_btn = QtWidgets.QPushButton("Halt DevOps lane")
        self.halt_btn.setToolTip(_HALT_TIP)
        self.halt_btn.clicked.connect(self.halt_requested.emit)
        frow.addWidget(self.halt_btn)
        self.resume_btn = QtWidgets.QPushButton("Resume DevOps lane")
        self.resume_btn.setToolTip(_RESUME_TIP)
        self.resume_btn.clicked.connect(self.resume_requested.emit)
        frow.addWidget(self.resume_btn)
        lay.addWidget(footer)
        self.footer = footer
        self._footer_row = frow

        self._snapshot: MonitorSnapshot | None = None
        #: Set by a page that knows the Studio's own domain list (the Local mesh page).
        self.extra_domains: tuple[str, ...] = ()
        self.own_domain: str = ""
        self._row_keys: list[str] = []
        self._buttons: dict[str, QtWidgets.QPushButton] = {}
        self._button_urls: dict[str, str] = {}
        self._scale_cells: dict[str, ReplicaStrip] = {}
        #: Pending targets, kept BY KEY across rebuilds — a pod appearing above this
        #: row must not discard a target the operator chose. Cleared when reality
        #: reaches it (see ReplicaStrip) or when the row is gone for good.
        self._scale_targets: dict[str, int] = {}
        self._scale_busy = False
        self.set_view_session(False)
        # No snapshot yet is UNKNOWN, not 'down'. The halt must not be offered
        # before anything has been read (I5).
        self.set_kind_lane(None, "no snapshot has been taken yet", halted=None)

    # ── what the page reads ──────────────────────────────────────────────────────
    @property
    def snapshot(self) -> MonitorSnapshot | None:
        return self._snapshot

    def row_key(self, row: int) -> str:
        return self._row_keys[row] if 0 <= row < len(self._row_keys) else ""

    def row_of(self, key: str) -> int:
        try:
            return self._row_keys.index(key)
        except ValueError:
            return -1

    def button_for(self, key: str) -> QtWidgets.QPushButton | None:
        return self._buttons.get(key)

    def scale_cell(self, key: str) -> ReplicaStrip | None:
        """The row's −/+/Apply strip, or None when that row offers none."""
        return self._scale_cells.get(key)

    def scale_target(self, key: str) -> int:
        """What Apply on that row would ask for right now."""
        cell = self._scale_cells.get(key)
        return cell.target if cell is not None else 0

    def hide_view_controls(self, why: str) -> None:
        """Take the two `make view` buttons off THIS mount.

        Used by pages that do not own the `make view` session. A disabled button with
        an explanation is still a button an operator presses; a mount that cannot run
        the verb says so in the note instead of showing a control that answers nothing.
        """
        for b in (self.view_up_btn, self.view_down_btn):
            b.setVisible(False)
            b.setToolTip(why)

    def set_view_session(self, live: bool, lane: str = "") -> None:
        """Arm exactly ONE of the view buttons — never both — from the live-doors
        answer: 'Open' when no session serves, 'Stop' when one does. ``lane`` is
        the lane that session serves (the snapshot's ``view_lane``), named in the
        tooltip so a session serving a lane that is no longer up is not mistaken
        for the one the rows use."""
        self.view_up_btn.setEnabled(not live)
        self.view_down_btn.setEnabled(live)
        # BOTH tooltips, BOTH branches. Writing only one per branch left the other
        # holding the previous state's sentence, so after the first flip the ENABLED
        # button explained why it was disabled ("No `make view` session is running."
        # on a live Stop button, and vice versa).
        if live:
            which = f"the {lane} lane's doors" if lane else "its lane's doors"
            self.view_up_btn.setToolTip(_VIEW_UP_LIVE_TIP.format(which=which))
            self.view_down_btn.setToolTip(_VIEW_DOWN_TIP)
        else:
            self.view_up_btn.setToolTip(_VIEW_UP_TIP)
            self.view_down_btn.setToolTip(_VIEW_DOWN_IDLE_TIP)

    def take_lane_buttons(self) -> tuple[QtWidgets.QPushButton, QtWidgets.QPushButton]:
        """Hand Halt and Resume to a page that shows them on the Kubernetes lane's card
        (#1571 phase 2), out of this footer. They stay THIS widget's buttons:
        ``set_kind_lane`` still arms them and a press still emits ``halt_requested`` /
        ``resume_requested``, wherever they are drawn."""
        for btn in (self.halt_btn, self.resume_btn):
            self._footer_row.removeWidget(btn)
        return self.halt_btn, self.resume_btn

    # ── the kind lane's halt/resume gate ─────────────────────────────────────────
    def set_kind_lane(self, running, reason: str = "", halted=None) -> None:
        """Arm Halt and Resume from the kind lane's TWO tri-states, never a boolean.

        ``running`` is ``mesh_monitor.LaneState.running``: True, False, or **None**
        for "could not be established". Invariant I5 is that unknown is never "no",
        and this is where that bites hardest — a control that acts on an unknown lane
        is the run-ungated-lane.sh exit-5 mistake wearing a button. So None disables
        BOTH, and says why in the tooltip rather than leaving a dead control with a
        stale sentence on it.

        ``halted`` is ``LaneState.halted``, the SECOND tri-state, and it exists
        because a halted lane still reports running=True — the halt keeps the
        cluster. Without it the Studio offered Halt on an already-halted lane and
        Resume on one that was never halted, with nothing on screen saying which it
        was. True greys Halt and points at Resume; False greys Resume; **None** (the
        record could not be read) leaves both offered and says so, because unknown
        is not 'not halted' here either.

        Both tooltips are rewritten on EVERY branch. Writing only the disabled one
        left the enabled button explaining why it was disabled, which is the bug
        set_view_session above already had to fix once."""
        live = running is True
        self.halt_btn.setEnabled(live and halted is not True)
        self.resume_btn.setEnabled(live and halted is not False)
        if live:
            unknown = _HALT_STATE_UNKNOWN if halted is None else ""
            self.halt_btn.setToolTip(
                _HALT_TIP_ALREADY if halted is True else _HALT_TIP + unknown)
            self.resume_btn.setToolTip(
                _RESUME_TIP_NOT_HALTED if halted is False else _RESUME_TIP + unknown)
        elif running is None:
            why = (" (" + reason + ")") if reason else ""
            self.halt_btn.setToolTip(_HALT_TIP_UNKNOWN + why)
            self.resume_btn.setToolTip(_RESUME_TIP_UNKNOWN + why)
        else:
            self.halt_btn.setToolTip(_HALT_TIP_DOWN)
            self.resume_btn.setToolTip(_RESUME_TIP_DOWN)

    # ── the scale busy guard ─────────────────────────────────────────────────────
    def set_scale_busy(self, busy: bool, text: str = "") -> None:
        """ONE scale at a time, and the inline line says which one.

        The guard is on the WIDGET rather than per row: two `docker compose up`
        invocations against the same project race each other's container set, and the
        second one's ``--no-recreate`` does not protect the first one's work.
        """
        self._scale_busy = bool(busy)
        self.set_scale_status(text)
        for cell in self._scale_cells.values():
            cell.paint(cell.observed, busy=self._scale_busy)

    def set_scale_status(self, text: str) -> None:
        """The ONE inline line. Empty text hides it again, so a stale refusal never
        outlives the thing it refused."""
        self.scale_status.setText(text or "")
        self.scale_status.setVisible(bool(text))

    def scale_status_text(self) -> str:
        return self.scale_status.text()

    # ── rendering ────────────────────────────────────────────────────────────────
    def clear(self) -> None:
        """Drop every row. Used when nothing runs or the last read failed: showing
        stale rows as current is precisely the failure the monitor exists to fix."""
        self._snapshot = None
        for r in range(self.table.rowCount()):
            self.table.removeCellWidget(r, _MON_COL_OPEN)
            if self.scaling:
                self.table.removeCellWidget(r, _MON_COL_SCALE)
        self.table.setRowCount(0)
        self._row_keys = []
        self._buttons = {}
        self._button_urls = {}
        self._scale_cells = {}
        self._paint_domains(None)
        self._paint_onions(())

    def render(self, snap: MonitorSnapshot) -> None:
        """Repaint from a snapshot, preserving the selected row by key."""
        self._snapshot = snap
        units = sorted(snap.units, key=lambda u: (u.lane, u.namespace, u.name))
        keys = [u.key for u in units]
        selected_key = ""
        sel = self.table.selectionModel().selectedRows() if self.table.selectionModel() else []
        if sel:
            selected_key = self.row_key(sel[0].row())
        if keys != self._row_keys:
            self._rebuild_rows(keys)
        for r, u in enumerate(units):
            self._paint_row(r, u, snap)
        self._paint_domains(snap)
        self._paint_onions(tuple(getattr(snap, "onions", ()) or ()))
        if selected_key:
            r = self.row_of(selected_key)
            if r >= 0:
                self.table.selectRow(r)

    def _rebuild_rows(self, keys: list[str]) -> None:
        """The key set changed: reshape the table. Widgets for keys that vanished are
        dropped; the ones that survive are re-seated on their new row below."""
        for r in range(self.table.rowCount()):
            self.table.removeCellWidget(r, _MON_COL_OPEN)
            if self.scaling:
                self.table.removeCellWidget(r, _MON_COL_SCALE)
        self.table.setRowCount(len(keys))
        self._row_keys = list(keys)
        # a removed cell widget is deleted by Qt, so the cache is void: every surviving
        # door gets a fresh button on its new row in _paint_door, and every surviving
        # scalable row a fresh strip in _paint_scale. The PENDING TARGETS are keyed and
        # deliberately survive this — see _scale_targets.
        self._buttons = {}
        self._button_urls = {}
        self._scale_cells = {}

    def _paint_row(self, r: int, u: mesh_monitor.MeshUnit, snap=None) -> None:
        col = _colour(u.state)
        state_tip = u.reason or ("ready" if u.ready else u.phase)
        set_cell(self.table, r, _MON_COL_NAME, f"{u.namespace}/{u.name}",
                 tooltip=u.detail, colour=col)
        set_cell(self.table, r, _MON_COL_DOMAIN, u.domain_text,
                 tooltip=(u.domain_why or u.domain_text),
                 colour="" if u.domain else _GREY)
        set_cell(self.table, r, _MON_COL_LANE, u.lane,
                 tooltip=("docker compose project" if u.lane == "compose"
                          else "kind (Kubernetes) cluster"))
        set_cell(self.table, r, _MON_COL_STATE, f"{_glyph(u.state)} {u.phase}",
                 tooltip=state_tip, colour=col)
        set_cell(self.table, r, _MON_COL_K8S, u.cluster_path or _DASH,
                 tooltip=(u.cluster_path or "no Service selects this unit"),
                 colour="" if u.cluster_path else _GREY)
        set_cell(self.table, r, _MON_COL_EXT, u.external or _DASH,
                 tooltip=(u.external or "not reachable from outside the mesh"),
                 colour="" if u.external else _GREY)
        self._paint_door(r, u)
        if self.scaling:
            self._paint_scale(r, u, snap if snap is not None else self._snapshot)

    def _paint_door(self, r: int, u: mesh_monitor.MeshUnit) -> None:
        door = u.door
        url = door.url if door.openable else ""
        why = door.blocked
        if url:
            bad = unsafe_door_reason(url)      # the GUI-boundary HSTS gate
            if bad:
                url, why = "", bad
        key = u.key
        if url:
            # gaining (or keeping) a door: item OUT first, then the widget
            if self.table.item(r, _MON_COL_OPEN) is not None:
                self.table.takeItem(r, _MON_COL_OPEN)
            btn = self._buttons.get(key)
            if btn is None or self._button_urls.get(key) != url or \
                    self.table.cellWidget(r, _MON_COL_OPEN) is not btn:
                self.table.removeCellWidget(r, _MON_COL_OPEN)
                btn = QtWidgets.QPushButton(door.label or "Open")
                btn.setToolTip(f"Open {url} in your default browser"
                               + (" (through the `make view` door)" if door.via == "view"
                                  else ""))
                btn.clicked.connect(lambda _c=False, u_=url: self.open_requested.emit(u_))
                self.table.setCellWidget(r, _MON_COL_OPEN, btn)
                self._buttons[key] = btn
                self._button_urls[key] = url
        else:
            # losing (or never having) a door: widget OUT first, then the dash
            if self.table.cellWidget(r, _MON_COL_OPEN) is not None:
                self.table.removeCellWidget(r, _MON_COL_OPEN)
            self._buttons.pop(key, None)
            self._button_urls.pop(key, None)
            set_cell(self.table, r, _MON_COL_OPEN, _DASH,
                     tooltip=why or "no browser door", colour=_GREY)

    def _paint_scale(self, r: int, u: mesh_monitor.MeshUnit, snap) -> None:
        """The Replicas cell, under the same widget/item mutual exclusion as the door."""
        key = u.key
        target_spec = u.scale
        if not target_spec.scalable:
            if self.table.cellWidget(r, _MON_COL_SCALE) is not None:
                self.table.removeCellWidget(r, _MON_COL_SCALE)
            self._scale_cells.pop(key, None)
            self._scale_targets.pop(key, None)
            set_cell(self.table, r, _MON_COL_SCALE, _DASH,
                     tooltip=(target_spec.refused or "not scalable"), colour=_GREY)
            return
        if self.table.item(r, _MON_COL_SCALE) is not None:
            self.table.takeItem(r, _MON_COL_SCALE)
        cell = self._scale_cells.get(key)
        if cell is None or self.table.cellWidget(r, _MON_COL_SCALE) is not cell.widget:
            self.table.removeCellWidget(r, _MON_COL_SCALE)
            cell = ReplicaStrip(
                key, ceiling=mesh_monitor.MAX_REPLICAS,
                what=target_spec.describe(), minus_tip=_SCALE_MINUS_TIP,
                plus_tip=_SCALE_PLUS_TIP.format(ceiling=mesh_monitor.MAX_REPLICAS),
                apply_tip=_SCALE_APPLY_TIP)
            cell.minus.clicked.connect(lambda _c=False, k=key: self._bump(k, -1))
            cell.plus.clicked.connect(lambda _c=False, k=key: self._bump(k, +1))
            cell.apply.clicked.connect(lambda _c=False, k=key: self._apply(k))
            self.table.setCellWidget(r, _MON_COL_SCALE, cell.widget)
            self._scale_cells[key] = cell
        observed = mesh_monitor.replicas_now(snap, target_spec) if snap is not None else 0
        pending = self._scale_targets.get(key)
        if pending is None or pending == observed:
            self._scale_targets.pop(key, None)
            cell.target = observed
        else:
            cell.target = pending
        cell.what = target_spec.describe()
        cell.paint(observed, busy=self._scale_busy)

    def _bump(self, key: str, delta: int) -> None:
        cell = self._scale_cells.get(key)
        if cell is None:
            return
        want = cell.bump(delta)
        if want == cell.observed:
            self._scale_targets.pop(key, None)
        else:
            self._scale_targets[key] = want
        cell.paint(cell.observed, busy=self._scale_busy)

    #: What a scaling mount says when its Apply would emit into nothing. Named here
    #: because a test pins it and because the sentence has to name the fix, not just
    #: the fault — the operator cannot connect a signal, but whoever reads the bug
    #: report can.
    NO_SINK = ("This table is not wired to run a scale: the page that mounted it "
               "connected nothing to scale_requested. Nothing was run. Mount "
               "MeshMonitorSection, or connect scale_requested to an off-thread "
               "worker (see #336).")

    def _apply(self, key: str) -> None:
        cell = self._scale_cells.get(key)
        if cell is None or self._scale_busy:
            return
        # A GUI knob that silently does nothing is this repo's named failure mode, and
        # a bare MeshMonitorWidget(parent, scaling=True) is exactly how one would get
        # built — the column paints, the buttons arm, Apply emits into no receiver.
        # Refuse out loud instead. Fail-OPEN if the binding will not answer: a guard
        # that blocks a real scale would be worse than the bug it guards.
        if not has_receiver(self, self.scale_requested):
            self.set_scale_status(self.NO_SINK)
            return
        self.scale_requested.emit(key, int(cell.target))

    def forget_scale_target(self, key: str) -> None:
        """Drop a pending target — what the page calls when its scale FINISHED, so the
        next repaint shows the plain count rather than an arrow to a number that has
        already been asked for."""
        self._scale_targets.pop(key, None)

    # ── per-domain controls ───────────────────────────────────────────────────────
    def current_domain(self) -> str:
        return str(self.domain_combo.currentData() or "")

    def select_domain(self, domain: str) -> bool:
        i = self.domain_combo.findData(domain)
        if i >= 0:
            self.domain_combo.setCurrentIndex(i)
        return i >= 0

    def _paint_domains(self, snap) -> None:
        """Refill the combo from THIS snapshot's single-domain rows, keeping the
        chosen domain when it is still there, then re-arm the four buttons."""
        domains = snap.domains() if snap is not None else ()
        # The mesh's own domain (the superdomain the Domains step names) and every domain the
        # Studio's config lists are choices even when no row serves them yet, so the combo is
        # never empty on a mesh that is configured but not running.
        listed = list(domains) + [d for d in self.extra_domains if d and d not in domains]
        if self.own_domain and self.own_domain not in listed:
            listed.insert(0, self.own_domain)
        keep = self.current_domain()
        want = []
        for d in sorted(listed, key=lambda x: (x != self.own_domain, x)):
            n = sum(1 for u in (snap.units if snap is not None else ()) if u.domain == d)
            tag = "own domain, " if d == self.own_domain else ""
            want.append((f"{d} ({tag}{n} row{'s' if n != 1 else ''})", d))
        have = [(self.domain_combo.itemText(i), self.domain_combo.itemData(i))
                for i in range(self.domain_combo.count())]
        if have != want:
            self.domain_combo.blockSignals(True)
            self.domain_combo.clear()
            for text, d in want:
                self.domain_combo.addItem(text, d)
            if keep:
                i = self.domain_combo.findData(keep)
                if i >= 0:
                    self.domain_combo.setCurrentIndex(i)
            self.domain_combo.blockSignals(False)
        self._paint_domain_buttons()

    def domain_plan(self, verb: str):
        snap = self._snapshot
        dom = self.current_domain()
        if snap is None or not dom:
            return None
        return mesh_controls.domain_plan(snap.units, dom, verb)

    def domain_door(self, dom: str):
        """``(url, "")`` for the first openable door among this domain's rows, else
        ``("", why)``. Pure of Qt state, so a test can call it."""
        snap = self._snapshot
        rows = [u for u in (snap.units if snap else ()) if u.domain == dom]
        if not rows:
            return "", f"No rows belong to {dom} yet."
        for u in rows:
            if u.door.url and not u.door.blocked:
                return u.door.url, ""
        why = next((u.door.blocked for u in rows if u.door.blocked), "")
        return "", why or f"None of {dom}'s rows has a door."

    def _domain_open_clicked(self) -> None:
        dom = self.current_domain()
        if not dom:
            return
        url, why = self.domain_door(dom)
        if url:
            self.open_requested.emit(url)
        else:
            self.domain_note.setText(f"Not opened: {why}")

    def _paint_domain_buttons(self) -> None:
        dom = self.current_domain()
        has = bool(dom)
        self.domain_combo.setEnabled(has and not self._domain_busy)
        self.domain_open_btn.setEnabled(has)
        if not has:
            self.domain_note.setText(_DOMAIN_NONE)
        for verb, b in self.domain_btns.items():
            plan = self.domain_plan(verb) if has else None
            if plan is None:
                b.setEnabled(False)
                b.setToolTip(_DOMAIN_VERB_TIPS[verb] + "\n\n" + _DOMAIN_NONE)
                continue
            b.setEnabled(bool(plan.targets) and not self._domain_busy)
            b.setToolTip(_DOMAIN_VERB_TIPS[verb] + "\n\nNow: " + plan.summary())
        if has:
            rows = [u for u in (self._snapshot.units if self._snapshot else ())
                    if u.domain == dom]
            self.domain_note.setText(
                f"{dom}: " + ", ".join(f"{u.name} ({u.phase})" for u in rows)
                + ". Rows labelled 'All domains' are shared and never touched here.")

    def selected_unit(self):
        """The MeshUnit of the highlighted row, or None."""
        sel = self.table.selectionModel().selectedRows() if self.table.selectionModel() \
            else []
        if not sel or self._snapshot is None:
            return None
        key = self.row_key(sel[0].row())
        for u in self._snapshot.units:
            if u.key == key:
                return u
        return None

    def _paint_row_buttons(self) -> None:
        u = self.selected_unit()
        busy = getattr(self, "_domain_busy", False)
        if u is None:
            self.row_label.setText("Selected row: none")
            for b in self.row_btns.values():
                b.setEnabled(False)
                b.setToolTip("")
            self.row_copy_btn.setEnabled(False)
            return
        self.row_label.setText(f"Selected row: {u.name}")
        reasons = []
        for verb, b in self.row_btns.items():
            argv, why = mesh_controls.control_argv(u, verb)
            skip = "" if verb in ("logs", "describe", "events") else \
                mesh_controls._wanted(u, verb)
            b.setEnabled(not busy and not why and not skip)
            b.setToolTip(why or skip or mesh_controls.command_text(u, verb))
            if (why or skip) and verb in ("restart", "logs"):
                reasons.append(f"{mesh_controls.VERB_WORDS[verb]}: {why or skip}")
        self.row_copy_btn.setEnabled(bool(u.control.kind and u.control.name))
        self.row_label.setToolTip("  ·  ".join(reasons) if reasons else
                                  f"{u.lane} · {u.phase}" +
                                  (f" · {u.reason}" if u.reason else ""))

    NO_UNIT_SINK = ("This table is not wired to run a row's controls: the page that "
                    "mounted it connected nothing to unit_action_requested. Nothing "
                    "was run.")

    def _row_clicked(self, verb: str) -> None:
        u = self.selected_unit()
        if u is None or getattr(self, "_domain_busy", False):
            return
        if not has_receiver(self, self.unit_action_requested):
            self.set_scale_status(self.NO_UNIT_SINK)
            return
        self.unit_action_requested.emit(u.key, verb)

    def _row_copy_clicked(self) -> None:
        u = self.selected_unit()
        if u is None:
            return
        verb = "restart" if self.row_btns["restart"].isEnabled() else "logs"
        QtWidgets.QApplication.clipboard().setText(mesh_controls.command_text(u, verb))
        self.set_scale_status(f"Copied the {verb} command for {u.name}.")

    def _follow_selection(self) -> None:
        self._paint_row_buttons()
        sel = self.table.selectionModel().selectedRows() if self.table.selectionModel() \
            else []
        if not sel or self._snapshot is None:
            return
        key = self.row_key(sel[0].row())
        for u in self._snapshot.units:
            if u.key == key and u.domain:
                self.select_domain(u.domain)
                return

    #: What a mount whose domain strip would emit into nothing says (see NO_SINK).
    NO_DOMAIN_SINK = ("This table is not wired to run a domain's controls: the page "
                      "that mounted it connected nothing to domain_action_requested. "
                      "Nothing was run.")

    def _domain_clicked(self, verb: str) -> None:
        dom = self.current_domain()
        if not dom or self._domain_busy:
            return
        if not has_receiver(self, self.domain_action_requested):
            self.set_scale_status(self.NO_DOMAIN_SINK)
            return
        self.domain_action_requested.emit(dom, verb)

    def set_domain_busy(self, busy: bool, text: str = "") -> None:
        """ONE domain action at a time; the inline line says which."""
        self._domain_busy = bool(busy)
        self.set_scale_status(text)
        self._paint_domain_buttons()
        self._paint_row_buttons()

    def show_logs(self, title: str, text: str) -> None:
        self.logs_title.setText(title)
        self.logs_view.setPlainText(text or "(no log lines)")
        self.logs_box.setVisible(True)
        # In the bottom panel the box opens below the fold of the tab's scroll area;
        # bring it into view, or the press looks like it did nothing. After the
        # layout has placed it (the next turn of the event loop).
        QtCore.QTimer.singleShot(0, self._reveal_logs)

    def _reveal_logs(self) -> None:
        try:
            w = self.parentWidget()
            while w is not None and not isinstance(w, QtWidgets.QScrollArea):
                w = w.parentWidget()
            if w is not None and self.logs_box.isVisible():
                w.ensureWidgetVisible(self.logs_box, 0, 0)
        except RuntimeError:                    # the widget went away first
            pass

    # ── onions ───────────────────────────────────────────────────────────────────
    def onion_buttons(self, login: str):
        """``(open, copy)`` for that onion login address, or None."""
        return self._onion_rows.get(login)

    def _paint_onions(self, onions: tuple) -> None:
        """One row per onion, rebuilt only when the set changed (a 10 s repaint must
        not recreate buttons under the cursor)."""
        if onions == self._onions_shown:
            return
        self._onions_shown = onions
        while self.onion_grid.count():
            item = self.onion_grid.takeAt(0)
            w = item.widget()
            if w is not None:
                w.setParent(None)
                w.deleteLater()
        self._onion_rows = {}
        for r, o in enumerate(onions):
            who = QtWidgets.QLabel(o.domain + (" (the mesh's own)" if o.primary else ""))
            # elided to its cell (the full address is the tooltip, and Copy copies it
            # whole): a 70-character onion must not set the width of the Tor half
            addr = _ElidedAddress(o.login)
            argv = mesh_controls.tor_browser_argv(o.login)
            open_b = QtWidgets.QPushButton("Open in Tor Browser")
            if argv:
                open_b.setToolTip(_ONION_OPEN_TIP.format(login=o.login, cmd=argv[0]))
            else:
                open_b.setEnabled(False)
                open_b.setToolTip(mesh_controls.tor_browser_missing_reason())
            open_b.clicked.connect(
                lambda _c=False, u=o.login: self.onion_open_requested.emit(u))
            copy_b = QtWidgets.QPushButton("Copy")
            copy_b.setToolTip(_ONION_COPY_TIP.format(login=o.login))
            copy_b.clicked.connect(lambda _c=False, u=o.login: self._copy_onion(u))
            self.onion_grid.addWidget(who, r, 0)
            self.onion_grid.addWidget(addr, r, 1)
            self.onion_grid.addWidget(open_b, r, 2)
            self.onion_grid.addWidget(copy_b, r, 3)
            if not o.primary:
                # The mesh's own address is never replaced from here (the rule the
                # console and the Tor container share); a domain's own can be.
                new_b = QtWidgets.QPushButton("New address…")
                new_b.setToolTip(f"Replace {o.domain}'s Tor address on the running "
                                 "mesh. Asks first; the old address stops working.")
                new_b.clicked.connect(
                    lambda _c=False, d=o.domain: self._renew_onion(d))
                self.onion_grid.addWidget(new_b, r, 4)
            self._onion_rows[o.login] = (open_b, copy_b)
        self.onion_grid.setColumnStretch(1, 1)
        self.onion_title.setText(f"Tor addresses ({len(onions)})")
        self.onion_box.setVisible(bool(onions))

    def _renew_onion(self, domain: str) -> None:
        """A domain's "New address…": show the shared row for that domain, already asking."""
        if self.onion_renew.busy():
            return
        self.onion_renew.set_domain(domain)
        self.onion_renew.setVisible(True)
        self.onion_renew.button.click()

    def _copy_onion(self, login: str) -> None:
        cb = QtWidgets.QApplication.clipboard()
        if cb is not None:
            cb.setText(login)
        self.set_scale_status(f"Copied {login} — paste it into Tor Browser.")

    # ── footer ───────────────────────────────────────────────────────────────────
    def addresses_text(self) -> str:
        return mesh_monitor.addresses_text(self._snapshot) if self._snapshot else ""

    def _copy_clicked(self) -> None:
        text = self.addresses_text()
        cb = QtWidgets.QApplication.clipboard()
        if cb is not None:
            cb.setText(text)
        self.copy_requested.emit(text)

    def door_urls(self) -> list[str]:
        """Every URL an Open button currently carries — what the HSTS test reads."""
        return list(self._button_urls.values())


# ── the mountable section ──────────────────────────────────────────────────────────

class MeshMonitorProbe(QtCore.QThread):
    """Read BOTH lanes of the running mesh off the GUI thread, for the monitor table.

    A second copy of ``localmesh._MonitorProbe``, and the reason is MECHANICAL, not
    taste: ``localmesh.py`` imports THIS module (``from ._mesh_monitor_widget import
    MeshMonitorWidget``), so importing back from it here is a circular import that
    fails at interpreter start. The dedup therefore has to run the other way — this
    class is the canonical one, and ``localmesh._MonitorProbe`` becomes an alias of it
    — and ``localmesh.py`` is the file #336 forbade this lane from touching. Filed as
    a follow-up.

    Until then the drift the duplication invites is PINNED rather than hoped about:
    ``test_localmesh_monitor.test_the_two_monitor_probes_have_not_drifted`` compares
    the two classes' constructor signature, signal and both run() paths, so a change to
    one that the other does not get fails.

    The shape is identical on purpose — ``mesh_monitor.snapshot()`` is `kind get
    clusters` + ONE `kubectl get … -A -o json` + `docker inspect` + `docker compose
    ps`, each bounded and together up to ~25 s on a hung daemon, so it is never
    called inline.

    Never raises: snapshot() already folds every failure into LaneState.error, and an
    exception escaping run() would leave the table frozen on a stale snapshot with no
    way to say so.
    """
    result = Signal(object)                     # mesh_monitor.MonitorSnapshot

    def __init__(self, generator_dir: str, node, parent=None, *, hints=None):
        super().__init__(parent)
        self._dir = generator_dir
        self._node = node
        #: mesh_monitor.DomainHints from the mounting page's config, or None (rows
        #: then take a domain from their labels only)
        self._hints = hints

    def run(self):                              # noqa: D102 — QThread contract
        try:
            self.result.emit(mesh_monitor.snapshot(self._dir, self._node,
                                                   hints=self._hints))
        except Exception as e:                  # noqa: BLE001 — never kill the page
            self.result.emit(mesh_monitor.MonitorSnapshot(
                taken_at=time.strftime("%H:%M:%S"),
                compose=mesh_monitor.LaneState(None, error=str(e)),
                kind=mesh_monitor.LaneState(None, error=str(e)),
                errors=(f"the monitor read failed: {type(e).__name__}: {e}",)))


class MeshScaleWorker(QtCore.QThread):
    """ONE ``mesh_monitor.scale`` off the GUI thread.

    `docker compose up --scale` pulls and starts containers; `kubectl scale` waits on
    the API server. Neither belongs on the thread that has to keep repainting the table
    that shows the result, and a hung daemon would freeze the window for the whole
    ceiling (``SCALE_TIMEOUT_S``).
    """
    done = Signal(bool, str)

    def __init__(self, generator_dir: str, node, unit, replicas: int, parent=None):
        super().__init__(parent)
        self._dir = generator_dir
        self._node = node
        self._unit = unit
        self._n = int(replicas)

    def run(self):                              # noqa: D102 — QThread contract
        try:
            ok, text = mesh_monitor.scale(self._dir, self._node, self._unit, self._n)
        except Exception as e:                  # noqa: BLE001 — a worker never dies mute
            ok, text = False, f"the scale failed: {type(e).__name__}: {e}"
        self.done.emit(bool(ok), str(text))


class MeshDomainWorker(QtCore.QThread):
    """ONE domain's Start / Stop / Restart / Logs off the GUI thread
    (``mesh_controls.run_domain_action``: a ``docker stop`` waits up to 10 s per
    container). Emits the DomainResult; never raises."""
    done = Signal(object)

    def __init__(self, generator_dir: str, node, units, domain: str, verb: str,
                 parent=None):
        super().__init__(parent)
        self._dir = generator_dir
        self._node = node
        self._units = tuple(units)
        self._domain = domain
        self._verb = verb

    def run(self):                              # noqa: D102 — QThread contract
        try:
            res = mesh_controls.run_domain_action(self._dir, self._node, self._units,
                                                  self._domain, self._verb)
        except Exception as e:                  # noqa: BLE001 — a worker never dies mute
            res = mesh_controls.DomainResult(
                False, f"{self._verb} {self._domain} failed: {type(e).__name__}: {e}")
        res.domain, res.verb = self._domain, self._verb
        self.done.emit(res)


class MeshUnitWorker(QtCore.QThread):
    """ONE row's action off the GUI thread (``mesh_controls.run_unit_action``)."""
    done = Signal(object)

    def __init__(self, generator_dir: str, node, unit, verb: str, parent=None):
        super().__init__(parent)
        self._dir, self._node, self._unit, self._verb = generator_dir, node, unit, verb

    def run(self):                              # noqa: D102 — QThread contract
        try:
            res = mesh_controls.run_unit_action(self._dir, self._node, self._unit,
                                                self._verb)
        except Exception as e:                  # noqa: BLE001
            res = mesh_controls.DomainResult(
                False, f"{self._verb} {self._unit.name} failed: {type(e).__name__}: {e}")
        res.domain, res.verb = self._unit.name, self._verb
        self.done.emit(res)


def start_unit_action(host, monitor, units, key: str, verb: str, node,
                      generator_dir: str, on_done) -> bool:
    """Shared by both mounts: run ``verb`` on the row ``key`` through the host's one
    ``_domain_worker`` slot (a row and a domain act on the same containers, so they
    take turns). Returns whether it started."""
    unit = next((u for u in units if u.key == key), None)
    if unit is None:
        monitor.set_scale_status("That row is gone — press Refresh.")
        return False
    monitor.set_domain_busy(
        True, f"{mesh_controls.VERB_WORDS.get(verb, verb)} {unit.name}…")
    worker = own_probe(host, "_domain_worker",
                       MeshUnitWorker(generator_dir, node, unit, verb))
    worker.done.connect(on_done)
    worker.start()
    return True


class MeshMonitorSection(QtCore.QObject):
    """The monitor, ready to drop onto a page: widget + collapsible + probe + timer +
    the ONE gate that writes ``setEnabled``, the note and the section title.

    Written once here so the two emulation faces cannot grow two versions of it — the
    same reason ``_emulation_common`` exists — and kept OUT of that module only because
    it would import this one back (``MeshMonitorWidget`` already imports its table
    delegates from there).

    It reproduces ``LocalMeshPage._sync_monitor_gate``'s TRI-STATE, which is the part of
    the contract that is easy to get subtly wrong: a lane whose answer could not be
    ESTABLISHED reads "checking" / "could not read", never "no mesh running" — and a
    failed read CLEARS the rows, because showing stale rows as current is the failure
    the monitor exists to fix.

    The page owns nothing but the mount and three lifecycle calls
    (:meth:`start`, :meth:`stop`, :meth:`shutdown`).
    """

    #: Same cadence as the local-mesh page's monitor, and for the same reason: this is
    #: two shell round trips, not a subscription.
    POLL_MS = 10_000

    def __init__(self, page, generator_dir: str, node_factory, *,
                 title: str = "Running mesh — pods, addresses and doors",
                 scaling: bool = True, what: str = "", hints_fn=None):
        super().__init__(page)
        self.page = page
        self.generator_dir = generator_dir
        self._node_factory = node_factory
        #: ``() -> mesh_monitor.DomainHints`` asked on every read (the config can
        #: change between reads), or None: rows then take a domain from their labels
        #: and from each other only. See :func:`emulation_hints`.
        self._hints_fn = hints_fn
        self.title = title
        #: One sentence naming WHAT this mount reads, appended to the empty-state note.
        #: The emulation screens need it: their own tables are emulated QEMU guests and
        #: this one is the host's compose project and kind cluster, which is a different
        #: mesh entirely.
        self.what = what
        self.snapshot: mesh_monitor.MonitorSnapshot | None = None
        self.monitor = MeshMonitorWidget(page, scaling=scaling)
        self.section = collapsible(title, self.monitor, False)
        self.section.toggle.toggled.connect(self._on_toggled)
        self.monitor.refresh_requested.connect(lambda: self.refresh("button"))
        self.monitor.open_requested.connect(self._open_door)
        self.monitor.scale_requested.connect(self._scale)
        self.monitor.domain_action_requested.connect(self._domain_action)
        self.monitor.unit_action_requested.connect(self._unit_action)
        self.monitor.onion_open_requested.connect(self._open_onion)
        self.timer = QtCore.QTimer(self)
        self.timer.setInterval(self.POLL_MS)
        self.timer.timeout.connect(self._tick)
        self._scaling_key = ""
        #: Threads shutdown() gave up waiting for. See shutdown().
        self.abandoned: tuple[str, ...] = ()
        self._sync_gate()

    # ── mounting and lifecycle ───────────────────────────────────────────────────
    def mount(self, layout) -> None:
        layout.addWidget(self.section)

    def start(self) -> None:
        """The page became visible. Poll only if the operator left it expanded — a
        folded section costs nothing, which is the whole point of folding it."""
        if self.section.is_expanded():
            self.refresh("shown")
            self.timer.start()

    def stop(self) -> None:
        """Off screen, off the clock (the emulation pages' own hideEvent rule)."""
        self.timer.stop()

    #: What ``shutdown`` will wait, per thread, before it gives up — NOT the verb's
    #: own ceiling. A snapshot is bounded near 25 s so it is given 30; a scale's
    #: ceiling is ``SCALE_TIMEOUT_S`` (180 s, and a compose scale that has to BUILD
    #: can want all of it), and freezing the window for three minutes because the
    #: operator pressed Back is not a trade this page gets to make. See the docstring.
    SHUTDOWN_WAIT_MS = {"_probe": 30_000, "_scale_worker": 5_000,
                        "_domain_worker": 5_000}

    def shutdown(self) -> tuple[str, ...]:
        """Page teardown: stop the clock, wait a BOUNDED moment per thread, and answer
        which threads were still running when that moment ran out.

        IT DOES NOT DRAIN, and the earlier docstring here said it did. ``_probe`` gets
        30 s, which is longer than a snapshot's own ~25 s ceiling, so in practice it
        does land. ``_scale_worker`` gets 5 s against a 180 s ceiling, so a
        ``docker compose up --scale`` in flight when the operator leaves the page is
        ABANDONED here: it keeps running to completion in the background, unobserved,
        and its result reaches no status line because the page that would show it is
        gone. That is deliberate — the alternative is a three-minute frozen window on a
        Back press — but it is a fact about this method, not a drain.

        Nothing is killed and nothing leaks: ``own_probe`` un-parents both threads and
        holds them in ``_IN_FLIGHT`` for as long as they run, so ``~QWidget``'s
        ``deleteChildren`` cannot reach them and the qFatal that motivated all of this
        cannot fire. The wait is therefore politeness plus an ANSWER, not safety.

        Returns the attribute names still running, so a caller (and a test) can see the
        abandonment rather than infer it. A ``RuntimeError`` from ``wait`` means the
        C++ wrapper is already gone — that thread is finished, not stranded.
        """
        self.timer.stop()
        still: list[str] = []
        for attr, ms in self.SHUTDOWN_WAIT_MS.items():
            t = getattr(self, attr, None)
            if t is None:
                continue
            try:
                if not t.wait(ms):
                    still.append(attr)
            except RuntimeError:
                continue
        if still:
            # The page is going away, so this cannot be shown to the operator; it is
            # for the log the Studio keeps, which is where an orphaned compose scale
            # would otherwise be invisible.
            self.abandoned = tuple(still)
        return tuple(still)

    # ── reading ──────────────────────────────────────────────────────────────────
    def refresh(self, reason: str = "") -> bool:
        """Kick off ONE off-thread snapshot. Re-entrant-safe: a probe already in flight
        is left alone rather than stacking threads."""
        if probe_running(self, "_probe"):
            return False
        try:
            node = self._node_factory()
        except Exception as e:                  # noqa: BLE001 — a bad config, not a crash
            self.snapshot = mesh_monitor.MonitorSnapshot(
                taken_at=time.strftime("%H:%M:%S"),
                compose=mesh_monitor.LaneState(None, error=str(e)),
                kind=mesh_monitor.LaneState(None, error=str(e)),
                errors=(f"no stack node to ask: {type(e).__name__}: {e}",))
            self._sync_gate()
            return True
        self._node = node
        hints = None
        if self._hints_fn is not None:
            try:
                hints = self._hints_fn()
            except Exception:                   # noqa: BLE001 — hints, not facts
                hints = None
        probe = own_probe(self, "_probe",
                          MeshMonitorProbe(self.generator_dir, node, hints=hints))
        probe.result.connect(self._on_snapshot)
        probe.start()
        self._sync_gate()
        return True

    def _tick(self) -> None:
        if not (self.page.isVisible() and self.section.is_expanded()):
            # STOP, do not just skip: a section collapsed between _on_toggled and the
            # next tick otherwise keeps a 10 s no-op timer alive for the life of the
            # page. start() and _on_toggled(True) are the only things that start it.
            self.timer.stop()
            return
        if probe_running(self, "_probe"):
            return
        self.refresh("tick")

    def _on_toggled(self, on: bool) -> None:
        if on:
            self.refresh("expanded")
            self.timer.start()
        else:
            self.timer.stop()

    def _on_snapshot(self, snap) -> None:
        self.snapshot = snap
        self.monitor.set_view_session(bool(getattr(snap, "view_doors", ())),
                                      lane=str(getattr(snap, "view_lane", "") or ""))
        self._sync_gate()

    # ── the ONE gate ─────────────────────────────────────────────────────────────
    def _sync_gate(self) -> None:
        """The only writer of ``setEnabled`` on the widget, of its note and of the
        section title. Tri-state: unknown is "checking…", never "no mesh"; a failed read
        clears the rows and says so."""
        mon = self.monitor
        snap = self.snapshot
        title = self.title
        tail = (" " + self.what) if self.what else ""
        if snap is None:
            mon.setEnabled(False)
            mon.clear()
            note = ("Checking what is running…" if probe_running(self, "_probe")
                    else "Not read yet — expand this section or press Refresh.")
            mon.note.setText(note + tail)
            self.section.toggle.setText(f"{title} — checking…".replace("&", "&&"))
            return
        ready, total = snap.ready_counts
        lanes = (f"compose {_lane_word(snap.compose)} · kind {_lane_word(snap.kind)}")
        # Once a first snapshot exists, every later refresh re-renders THAT one until
        # the new read lands, and "read 10:00:01" beside rows that are being re-read
        # reads as fresh. Say which it is; the "Checking what is running…" branch above
        # only ever fires while there is no snapshot at all.
        rereading = " Re-reading…" if probe_running(self, "_probe") else ""
        if snap.any_running:
            mon.setEnabled(True)
            mon.render(snap)
            note = f"{ready}/{total} ready · {lanes} · read {snap.taken_at}.{rereading}"
            extra = list(snap.errors) + list(snap.notes)
            if extra:
                note += "\n" + " ".join(extra)
            mon.note.setText(note)
            self.section.toggle.setText(
                f"{title} — {ready}/{total} ready".replace("&", "&&"))
        elif snap.any_unknown:
            mon.setEnabled(False)
            mon.clear()
            why = " ".join(snap.errors) or " · ".join(
                f"{name}: {lane.error or lane.detail or 'not established'}"
                for name, lane in (("kind", snap.kind), ("compose", snap.compose))
                if lane.running is None)
            mon.note.setText("Could not read the running mesh: " + why + tail + rereading)
            self.section.toggle.setText(
                f"{title} — could not read".replace("&", "&&"))
        else:
            mon.setEnabled(False)
            mon.clear()
            note = "No mesh is running." + tail + rereading
            if snap.errors or snap.notes:
                note += " " + " ".join(list(snap.errors) + list(snap.notes))
            mon.note.setText(note)
            self.section.toggle.setText(
                f"{title} — nothing running".replace("&", "&&"))

    # ── the two actions ──────────────────────────────────────────────────────────
    def _open_door(self, url: str) -> None:
        """The URL was gated twice already (core + widget); a third refusal here is
        belt-and-braces, and the inline line says why."""
        why = mesh_monitor.unsafe_door_reason(url)
        if why:
            self.monitor.set_scale_status(f"Not opened: {why}")
            return
        QtGui.QDesktopServices.openUrl(QtCore.QUrl(url))

    def _open_onion(self, url: str) -> None:
        why = open_in_tor_browser(url)
        self.monitor.set_scale_status(f"Not opened: {why}" if why
                                      else f"Opened {url} in Tor Browser.")

    def _domain_action(self, domain: str, verb: str) -> None:
        """A press on the per-domain strip: ONE action off the GUI thread, never
        while a scale runs (both act on the same containers)."""
        if probe_running(self, "_domain_worker"):
            return
        if probe_running(self, "_scale_worker"):
            self.monitor.set_scale_status(
                "Not run: a Replicas change is still running — wait for it.")
            return
        snap = self.snapshot
        if snap is None:
            self.monitor.set_scale_status("Nothing read yet — press Refresh.")
            return
        node = getattr(self, "_node", None)
        if node is None:
            try:
                node = self._node_factory()
            except Exception as e:              # noqa: BLE001
                self.monitor.set_scale_status(f"Cannot run: {type(e).__name__}: {e}")
                return
            self._node = node
        self.monitor.set_domain_busy(
            True, f"{mesh_controls.VERB_WORDS.get(verb, verb)} {domain}…")
        worker = own_probe(self, "_domain_worker",
                           MeshDomainWorker(self.generator_dir, node, snap.units,
                                            domain, verb))
        worker.done.connect(self._domain_done)
        worker.start()

    def _unit_action(self, key: str, verb: str) -> None:
        """A press on a row's own buttons: one action, off the GUI thread."""
        if probe_running(self, "_domain_worker") or probe_running(self, "_scale_worker"):
            self.monitor.set_scale_status("Not run: another action is still running.")
            return
        snap = self.snapshot
        if snap is None:
            self.monitor.set_scale_status("Nothing read yet — press Refresh.")
            return
        node = getattr(self, "_node", None)
        if node is None:
            try:
                node = self._node_factory()
            except Exception as e:              # noqa: BLE001
                self.monitor.set_scale_status(f"Cannot run: {type(e).__name__}: {e}")
                return
            self._node = node
        start_unit_action(self, self.monitor, snap.units, key, verb, node,
                          self.generator_dir, self._domain_done)

    def _domain_done(self, res) -> None:
        self.monitor.set_domain_busy(False, res.text)
        if getattr(res, "verb", "") in ("logs", "describe", "events"):
            word = mesh_controls.VERB_WORDS.get(res.verb, res.verb)
            self.monitor.show_logs(f"{word} — {getattr(res, 'domain', '')}", res.logs or res.text)
        else:
            self.refresh("post-domain-action")

    def _scale(self, key: str, replicas: int) -> None:
        """Apply on a row: run ONE scale off the GUI thread, behind the busy guard."""
        if probe_running(self, "_scale_worker"):
            return
        if probe_running(self, "_domain_worker"):
            self.monitor.set_scale_status(
                "Not scaled: a domain's Start/Stop/Restart is still running.")
            return
        snap = self.snapshot
        unit = None
        for u in (snap.units if snap is not None else ()):
            if u.key == key:
                unit = u
                break
        if unit is None:
            self.monitor.set_scale_status(
                "That row is no longer in the last read — press Refresh and try again.")
            return
        node = getattr(self, "_node", None)
        if node is None:
            try:
                node = self._node_factory()
            except Exception as e:              # noqa: BLE001
                self.monitor.set_scale_status(f"Cannot scale: {type(e).__name__}: {e}")
                return
            self._node = node
        self._scaling_key = key
        self.monitor.set_scale_busy(
            True, f"Scaling {unit.scale.describe()} to {replicas}…")
        worker = own_probe(self, "_scale_worker",
                           MeshScaleWorker(self.generator_dir, node, unit, replicas))
        worker.done.connect(self._scale_done)
        worker.start()

    def _scale_done(self, ok: bool, text: str) -> None:
        key, self._scaling_key = self._scaling_key, ""
        if key:
            self.monitor.forget_scale_target(key)
        self.monitor.set_scale_busy(False, text)
        # The count the table shows comes from the ROWS, so it only moves once the
        # lanes are read again — which is exactly why a finished scale re-reads.
        self.refresh("post-scale")


def emulation_hints(wiz) -> "mesh_monitor.DomainHints":
    """The domain hints for a Running mesh section on a page that is not the local-
    mesh page (qemu, mesh emulation): the window's local-mesh config when it has one,
    plus the names on the wizard's own Domains rows. Never raises — a wizard that has
    neither (a test double, a window opened in another mode) gives empty hints."""
    page = getattr(wiz, "localmesh_page", None)
    boot = getattr(page, "boot", None) if page is not None else None
    local_cfg = getattr(boot, "cfg", None) if boot is not None else None
    cfg = getattr(wiz, "cfg", None)
    domains = (getattr(cfg, "domains", None) or ()) if cfg is not None else ()
    try:
        return mesh_monitor.wizard_hints(local_cfg, domains)
    except Exception:                           # noqa: BLE001
        return mesh_monitor.DomainHints()


def _lane_word(lane) -> str:
    if lane.running is None:
        return "not established"
    return "up" if lane.running else "down"


__all__ = ["MeshMonitorWidget", "MeshMonitorProbe", "MeshScaleWorker",
           "MeshDomainWorker", "open_in_tor_browser", "emulation_hints",
           "MeshMonitorSection", "_MON_HEADERS", "_MON_HEADERS_SCALING",
           "_MON_COL_NAME", "_MON_COL_DOMAIN", "_MON_COL_LANE", "_MON_COL_STATE", "_MON_COL_K8S",
           "_MON_COL_EXT", "_MON_COL_OPEN", "_MON_COL_SCALE"]
