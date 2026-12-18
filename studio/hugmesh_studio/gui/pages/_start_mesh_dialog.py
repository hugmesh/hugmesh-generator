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
class StartChoice:
    """One mesh the dialog offers. ``refusal`` names why it cannot start now ("" when
    it can); the dialog shows it and keeps Start disabled for it."""
    key: str
    title: str
    plan: StartPlan
    refusal: str = ""


class StartMeshDialog(QtWidgets.QDialog):
    def __init__(self, choices: list[StartChoice], *, running_text: str,
                 selected: str = "", parent=None):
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
        self.resize(620, 560)

    # ── answers ──────────────────────────────────────────────────────────────────
    def choice(self) -> StartChoice | None:
        i = self.mesh_combo.currentIndex()
        return self._choices[i] if 0 <= i < len(self._choices) else None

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
        self.start_btn.setEnabled(bool(c) and not c.refusal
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
