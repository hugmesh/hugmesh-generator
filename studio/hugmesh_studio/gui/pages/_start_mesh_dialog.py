"""The Start dialog of the local-mesh page (the operator's ask, 2026-12-14).

"it's very hard to tell how to start and stop a mesh you're working on when the tray
can start a mesh that either be saved or be worked on. Make sure that the start
buttons at the bottom are redone to make it clear which mesh is running and select
which one and confirm before starting including a prompt showing which domains are
starting (internal and external) and if it is and should try to follow its golive
plan. The selected optoins preselected for that mesh's services available should be
selected as saved but unselectable with an indicator saying this was cahnged."

So Start opens this dialog instead of starting at once. It says which mesh is
running now, lets the operator pick which mesh to start (the one on the form, or a
saved one), and for that mesh lists:

* the names it answers on this computer and the public names it would publish;
* every domain's services as saved: ticked and greyed out (they are not chosen
  here), each domain the form changed since the saved record marked in amber;
* whether it is live now, and a box to go live again once it has started.

Nothing starts until the Start button here is pressed. The facts come from
core/start_plan.py; this file only draws them.
"""
from __future__ import annotations

from dataclasses import dataclass

from ..qt import Qt, QtWidgets
from ...core.start_plan import StartPlan
from ._docker_golive_dialog import STATEMENT

CHANGED_COLOUR = "#b26a00"
REFUSED_COLOUR = "#c62828"


@dataclass(frozen=True)
class StartLane:
    """One place a mesh can run (operator ask 2026-12-20: "start a mesh button menu
    doesn't show option to start in different lanes"). ``refusal`` names why it cannot
    be picked here ("" when it can); the lane is listed either way, greyed with it."""
    key: str           # "docker", "kind" or "qemu"
    title: str
    note: str = ""
    refusal: str = ""


#: The lanes in the order the menu lists them. The page passes its own copy with each
#: lane's refusal filled in; the dialog draws what it is given.
DEFAULT_LANES = (
    StartLane("docker", "Docker containers on this computer",
              "The mesh runs as Docker containers (make stack-up)."),
    StartLane("kind", "DevOps lane: local Kubernetes (kind)",
              "The mesh runs on a local Kubernetes cluster with ArgoCD (make kind-up), "
              "and its own images are built and loaded into it."),
    StartLane("qemu", "Emulated devices (QEMU)",
              "Boots the device images of a build as emulated devices.",
              "Needs device images from a build on this computer: start it from the "
              "Mesh emulation screen."),
)


@dataclass(frozen=True)
class StartChoice:
    """One mesh the dialog offers. ``refusal`` names why it cannot start now ("" when
    it can); the dialog shows it and keeps Start disabled for it."""
    key: str
    title: str
    plan: StartPlan
    refusal: str = ""


class StartMeshDialog(QtWidgets.QDialog):
    def __init__(self, choices: list[StartChoice], *, running_text: str,
                 selected: str = "", parent=None, lanes=DEFAULT_LANES,
                 lane: str = "docker", kind_addons=()):
        super().__init__(parent)
        self.setObjectName("start_mesh_dialog")
        self.setWindowTitle("Start a mesh")
        self._choices = list(choices)
        lay = QtWidgets.QVBoxLayout(self)

        self.running_label = QtWidgets.QLabel(running_text)
        self.running_label.setObjectName("start_mesh_running")
        self.running_label.setWordWrap(True)
        self.running_label.setStyleSheet("font-weight: bold;")
        lay.addWidget(self.running_label)

        row = QtWidgets.QHBoxLayout()
        row.addWidget(QtWidgets.QLabel("Mesh to start:"))
        self.mesh_combo = QtWidgets.QComboBox()
        self.mesh_combo.setObjectName("start_mesh_choice")
        for c in self._choices:
            self.mesh_combo.addItem(c.title, c.key)
        row.addWidget(self.mesh_combo, 1)
        lay.addLayout(row)

        # WHERE it runs (the lanes), and each lane's own options right under it: the
        # DevOps lane's add-ons used to sit as check boxes among the page's buttons.
        lrow = QtWidgets.QHBoxLayout()
        lrow.addWidget(QtWidgets.QLabel("Run it on:"))
        self.lane_combo = QtWidgets.QComboBox()
        self.lane_combo.setObjectName("start_mesh_lane")
        self._lanes = list(lanes)
        for i, ln in enumerate(self._lanes):
            self.lane_combo.addItem(ln.title, ln.key)
            if ln.refusal:
                item = self.lane_combo.model().item(i)
                if item is not None:
                    item.setEnabled(False)
                self.lane_combo.setItemData(i, ln.refusal, Qt.ItemDataRole.ToolTipRole)
        lrow.addWidget(self.lane_combo, 1)
        lay.addLayout(lrow)
        self.lane_note = QtWidgets.QLabel("")
        self.lane_note.setObjectName("start_mesh_lane_note")
        self.lane_note.setWordWrap(True)
        self.lane_note.setStyleSheet("color: gray;")
        lay.addWidget(self.lane_note)
        # (slug, label, checked, tooltip) for each DevOps-lane add-on
        self.addons_box = QtWidgets.QGroupBox("DevOps lane add-ons")
        self.addons_box.setObjectName("start_mesh_kind_addons")
        # three to a row: the lane has about twenty, and a single column would push
        # the mesh's facts below the window
        al = QtWidgets.QGridLayout(self.addons_box)
        self.addon_boxes: dict[str, QtWidgets.QCheckBox] = {}
        for n, (slug, label, checked, tip) in enumerate(kind_addons):
            box = QtWidgets.QCheckBox(label)
            box.setChecked(bool(checked))
            box.setToolTip(tip)
            al.addWidget(box, n // 3, n % 3)
            self.addon_boxes[slug] = box
        # One tick for the whole-mesh payload (KIND_ADDONS=all). It only ticks the boxes below, so the
        # operator can still untick one; it says what it costs, because "everything" needs a lot of RAM.
        self.all_addons_box = QtWidgets.QCheckBox("Everything (the whole mesh payload)")
        self.all_addons_box.setObjectName("start_mesh_kind_all_addons")
        self.all_addons_box.setToolTip(
            "Ticks every add-on below. The whole mesh needs roughly 16 GB of free RAM on top of the "
            "core lane; close image builds first on a 32 GB machine.")
        self._prev_addons: dict[str, bool] = {}
        self.all_addons_box.toggled.connect(self._all_addons_toggled)
        al.addWidget(self.all_addons_box, (len(kind_addons) + 2) // 3, 0, 1, 3)
        lay.addWidget(self.addons_box)
        lane_i = next((i for i, ln in enumerate(self._lanes)
                       if ln.key == lane and not ln.refusal), 0)
        self.lane_combo.setCurrentIndex(lane_i)
        self.lane_combo.currentIndexChanged.connect(self._lane_changed)

        # the per-mesh facts, rebuilt whenever the choice changes
        self.body = QtWidgets.QWidget()
        self.body_lay = QtWidgets.QVBoxLayout(self.body)
        self.body_lay.setContentsMargins(0, 0, 0, 0)
        scroll = QtWidgets.QScrollArea()
        scroll.setWidgetResizable(True)
        scroll.setFrameShape(QtWidgets.QFrame.Shape.NoFrame)
        scroll.setWidget(self.body)
        lay.addWidget(scroll, 1)

        self.go_live_check = QtWidgets.QCheckBox("")
        self.go_live_check.setObjectName("start_mesh_go_live")
        lay.addWidget(self.go_live_check)
        self.go_live_note = QtWidgets.QLabel("")
        self.go_live_note.setWordWrap(True)
        self.go_live_note.setStyleSheet("color: gray;")
        lay.addWidget(self.go_live_note)
        # go-live is configured but no tunnel token is saved: asked for once, here
        self.token_edit = QtWidgets.QLineEdit()
        self.token_edit.setObjectName("start_mesh_token")
        self.token_edit.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.token_edit.setPlaceholderText("Cloudflare tunnel token (saved for later starts)")
        self.token_edit.setStyleSheet("margin-left: 20px;")
        self.token_edit.setVisible(False)
        lay.addWidget(self.token_edit)
        # the same statement Go live… asks for: publishing is never ticked by default
        # without it (the tunnel script refuses without the confirmation)
        self.statement = QtWidgets.QCheckBox(STATEMENT)
        self.statement.setObjectName("start_mesh_statement")
        self.statement.setStyleSheet("margin-left: 20px;")
        lay.addWidget(self.statement)
        self.go_live_check.toggled.connect(self._sync)
        self.statement.toggled.connect(self._sync)
        self.token_edit.textChanged.connect(self._sync)

        self.refusal_label = QtWidgets.QLabel("")
        self.refusal_label.setObjectName("start_mesh_refusal")
        self.refusal_label.setWordWrap(True)
        self.refusal_label.setStyleSheet(f"color: {REFUSED_COLOUR};")
        lay.addWidget(self.refusal_label)

        btns = QtWidgets.QDialogButtonBox()
        self.start_btn = btns.addButton("Start",
                                        QtWidgets.QDialogButtonBox.ButtonRole.AcceptRole)
        self.start_btn.setObjectName("start_mesh_confirm")
        self.cancel_btn = btns.addButton(QtWidgets.QDialogButtonBox.StandardButton.Cancel)
        btns.accepted.connect(self.accept)
        btns.rejected.connect(self.reject)
        lay.addWidget(btns)

        self.mesh_combo.currentIndexChanged.connect(self._render)
        idx = next((i for i, c in enumerate(self._choices) if c.key == selected), 0)
        self.mesh_combo.setCurrentIndex(idx)
        self._render()
        self._lane_changed()
        self.resize(620, 560)

    # ── answers ──────────────────────────────────────────────────────────────────
    def choice(self) -> StartChoice | None:
        i = self.mesh_combo.currentIndex()
        return self._choices[i] if 0 <= i < len(self._choices) else None

    def chosen_lane(self) -> str:
        i = self.lane_combo.currentIndex()
        return self._lanes[i].key if 0 <= i < len(self._lanes) else "docker"

    def _all_addons_toggled(self, on: bool) -> None:
        if on:
            self._prev_addons = {k: b.isChecked() for k, b in self.addon_boxes.items()}
            for b in self.addon_boxes.values():
                b.setChecked(True)
        else:
            for k, b in self.addon_boxes.items():
                b.setChecked(self._prev_addons.get(k, b.isChecked()))

    def chosen_addons(self) -> dict[str, bool]:
        """slug -> ticked, for the DevOps lane's add-ons as this dialog leaves them."""
        return {s: b.isChecked() for s, b in self.addon_boxes.items()}

    def _lane_changed(self, *_a) -> None:
        i = self.lane_combo.currentIndex()
        ln = self._lanes[i] if 0 <= i < len(self._lanes) else None
        self.lane_note.setText((ln.note + (f" {ln.refusal}" if ln.refusal else ""))
                               if ln else "")
        self.addons_box.setVisible(bool(ln and ln.key == "kind" and self.addon_boxes))
        self._sync()

    def chosen_key(self) -> str:
        c = self.choice()
        return c.key if c else ""

    def go_live_after(self) -> bool:
        return (self.go_live_check.isEnabled() and self.go_live_check.isChecked()
                and self.statement.isChecked())

    def go_live_domains(self) -> tuple[str, ...]:
        """The public names going live after the start would publish."""
        c = self.choice()
        return tuple(c.plan.go_live_domains) if c and self.go_live_after() else ()

    def go_live_token(self) -> str:
        """The tunnel token typed here ("" when none was needed or entered); the page
        saves it before the start, so the dialog itself never writes a file."""
        c = self.choice()
        if not (c and c.plan.go_live_needs_token and self.go_live_after()):
            return ""
        return self.token_edit.text().strip()

    def _sync(self, *_a) -> None:
        c = self.choice()
        want = self.go_live_check.isEnabled() and self.go_live_check.isChecked()
        self.statement.setVisible(want)
        need_tok = bool(c and c.plan.go_live_needs_token)
        self.token_edit.setVisible(want and need_tok)
        lane_ok = not self._lanes or not self._lanes[self.lane_combo.currentIndex()].refusal
        self.start_btn.setEnabled(bool(c) and not c.refusal and lane_ok
                                  and (not want or self.statement.isChecked())
                                  and (not (want and need_tok) or bool(self.token_edit.text().strip())))

    # ── drawing ──────────────────────────────────────────────────────────────────
    def _clear_body(self) -> None:
        while self.body_lay.count():
            item = self.body_lay.takeAt(0)
            w = item.widget()
            if w is not None:
                w.hide()
                w.setParent(None)        # gone now, not at the next event loop turn
                w.deleteLater()

    def _label(self, text: str, *, bold=False, colour="", indent=0) -> QtWidgets.QLabel:
        lbl = QtWidgets.QLabel(text)
        lbl.setWordWrap(True)
        lbl.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
        style = []
        if bold:
            style.append("font-weight: bold;")
        if colour:
            style.append(f"color: {colour};")
        if indent:
            style.append(f"margin-left: {indent}px;")
        lbl.setStyleSheet(" ".join(style))
        self.body_lay.addWidget(lbl)
        return lbl

    def _render(self, *_a) -> None:
        self._clear_body()
        c = self.choice()
        if c is None:
            self.start_btn.setEnabled(False)
            return
        p = c.plan
        self.start_btn.setText(f"Start {p.label}")
        self._label(f"{'Production' if p.prod else 'Test'} mesh: {p.label}", bold=True)

        self._label("On this computer (internal):", bold=True)
        self._label(f"• {p.front_door} (the front door)", indent=12)
        for name in p.internal:
            self._label(f"• {name}", indent=12)
        if p.tor:
            self._label("• its Tor .onion address"
                        + (" (held until it goes live)" if p.prod else ""), indent=12)

        self._label("Public (external):", bold=True)
        if p.external:
            for name in p.external:
                self._label(f"• {name}", indent=12)
        else:
            self._label("• none: " + ("a test mesh is never published." if not p.prod
                                      else "no public domain is set."), indent=12)

        self._label("Services, as saved (change them on the Domain services step):",
                    bold=True)
        if not p.has_record:
            self._label("This mesh is not saved yet, so these are the form's choices.",
                        colour="gray", indent=12)
        self.service_boxes: list[QtWidgets.QCheckBox] = []
        for d in p.domains:
            head = self._label(d.name + (f"  ({d.changed})" if d.changed else ""),
                               colour=CHANGED_COLOUR if d.changed else "", indent=12)
            head.setObjectName("start_mesh_domain_changed" if d.changed
                               else "start_mesh_domain")
            if not d.services:
                self._label("no optional services chosen", colour="gray", indent=28)
            for svc in d.services:
                box = QtWidgets.QCheckBox(svc)
                box.setChecked(True)
                box.setEnabled(False)       # shown as saved, not chosen here
                box.setStyleSheet("margin-left: 28px;")
                self.body_lay.addWidget(box)
                self.service_boxes.append(box)
        self._label(f"Runs in all: {p.mesh_services}", colour="gray", indent=12)
        if p.changed_fields:
            self._label("The form changed this mesh since it was saved ("
                        + ", ".join(p.changed_fields) + "). "
                        + ("Start runs the form as it is now; save it to keep it."
                           if c.key == "form" else
                           "Start runs the SAVED settings, not the form's changes."),
                        colour=CHANGED_COLOUR)
        self.body_lay.addStretch(1)

        # go live: is it, and should it be again after the start
        if p.live_now:
            state = "It is live now at " + ", ".join(p.live_domains or ("its names",)) + "."
        else:
            state = "It is not live now."
        if p.go_live_blocker:
            self.go_live_check.setText("Go live after it starts")
            self.go_live_check.setChecked(False)
            self.go_live_check.setEnabled(False)
            self.go_live_note.setText(f"{state} {p.go_live_blocker}")
        else:
            self.go_live_check.setText("Go live after it starts: publish "
                                       + ", ".join(p.go_live_domains))
            self.go_live_check.setEnabled(True)
            self.go_live_check.setChecked(p.go_live_default)
            self.go_live_note.setText(
                state + (" Go live is set up for this mesh, so this is ticked; paste the "
                         "tunnel token once below and it is saved for later starts."
                         if p.go_live_needs_token else
                         " It was live before, so this is ticked." if p.go_live_default
                         else " Tick it to publish these names once the mesh runs.")
                + " Going live also needs the statement below ticked; untick going "
                  "live to start without publishing.")

        self.statement.setChecked(False)
        self.refusal_label.setText(c.refusal)
        self.refusal_label.setVisible(bool(c.refusal))
        self._sync()
