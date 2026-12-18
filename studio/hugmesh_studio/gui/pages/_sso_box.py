"""Sign-in options of the mesh running on this computer: which ways of signing in the
web login page offers right now, and where the operator adds the Google and Discord app
credentials that turn their buttons (and first-time registration through them) on.

A box inside the Users tab (``_people_tab.PeopleTab``). It shows what Casdoor will serve
(``core.mesh_sso.status``, read on Refresh, never just by opening the tab), and holds an
inline form for one provider at a time: client id, client secret (masked, never echoed,
never kept here: it goes to the Casdoor on this machine and the field is emptied the
moment it is sent), and whether first-time visitors may register through it. A provider
is reported ON only when the read-back says so.

No modal anywhere; every refusal is a line under the control that caused it; slots never
raise (a PyQt6 slot that raises aborts the process). The network calls run on the
people tab's one worker (``run``), so only one thing talks to Casdoor at a time.
"""
from __future__ import annotations

import html
import sys
import traceback

from ..qt import QtWidgets
from ...core import mesh_sso

__all__ = ["SignInOptionsBox"]

_MUTED = "color: gray;"
_WARN = "color: #a65d00;"


def _swallowed(where: str) -> None:
    try:
        sys.stderr.write(f"[sso box] {where} raised and was swallowed:\n"
                         f"{traceback.format_exc()}")
    except Exception:                           # noqa: BLE001
        pass


class SignInOptionsBox(QtWidgets.QGroupBox):
    """``target()`` -> (Target | None, why); ``generator_dir()`` -> str;
    ``run(fn, done, busy_text)`` runs ``fn`` off the GUI thread and calls ``done(result)``
    on it (PeopleTab._run)."""

    def __init__(self, target, generator_dir, run, parent=None):
        super().__init__("Ways to sign in on the web login page", parent)
        self.setObjectName("brand_sso_box")
        self._target, self._gd, self._run = target, generator_dir, run
        self._editing = ""
        lay = QtWidgets.QVBoxLayout(self)
        self.summary = QtWidgets.QLabel("Press Refresh to read the sign-in options.")
        self.summary.setObjectName("brand_sso_summary")
        self.summary.setWordWrap(True)
        self.summary.setStyleSheet(_MUTED)
        lay.addWidget(self.summary)

        row = QtWidgets.QHBoxLayout()
        row.setContentsMargins(0, 0, 0, 0)
        self.buttons: dict[str, tuple] = {}
        for kind in mesh_sso.KINDS:
            words = mesh_sso.KIND_WORDS[kind]
            add = QtWidgets.QPushButton(f"Set up {words} …")
            add.setObjectName(f"brand_sso_add_{kind}")
            add.setMinimumHeight(28)
            add.clicked.connect(lambda _c=False, k=kind: self.begin(k))
            off = QtWidgets.QPushButton(f"Turn {words} off")
            off.setObjectName(f"brand_sso_off_{kind}")
            off.setMinimumHeight(28)
            off.clicked.connect(lambda _c=False, k=kind: self.turn_off(k))
            row.addWidget(add)
            row.addWidget(off)
            self.buttons[kind] = (add, off)
        row.addStretch(1)
        lay.addLayout(row)

        # the inline form for ONE provider's app credentials
        self.form = QtWidgets.QWidget()
        self.form.setObjectName("brand_sso_form")
        fl = QtWidgets.QVBoxLayout(self.form)
        fl.setContentsMargins(0, 4, 0, 0)
        self.form_help = QtWidgets.QLabel("")
        self.form_help.setObjectName("brand_sso_help")
        self.form_help.setWordWrap(True)
        self.form_help.setStyleSheet(_MUTED)
        fl.addWidget(self.form_help)
        self.client_id = QtWidgets.QLineEdit()
        self.client_id.setObjectName("brand_sso_client_id")
        self.client_id.setPlaceholderText("client id (from the provider's developer console)")
        self.client_secret = QtWidgets.QLineEdit()
        self.client_secret.setObjectName("brand_sso_client_secret")
        self.client_secret.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.client_secret.setPlaceholderText("client secret (hidden; sent to this mesh only)")
        self.client_secret.setAccessibleName("Client secret")
        self.allow_signup = QtWidgets.QCheckBox(
            "Let first-time visitors register with it (otherwise only people who already "
            "have an account can use it)")
        self.allow_signup.setObjectName("brand_sso_signup")
        self.allow_signup.setChecked(True)
        for w in (self.client_id, self.client_secret, self.allow_signup):
            fl.addWidget(w)
        fr = QtWidgets.QHBoxLayout()
        fr.setContentsMargins(0, 0, 0, 0)
        self.save = QtWidgets.QPushButton("Turn it on")
        self.save.setObjectName("brand_sso_save")
        self.save.setMinimumHeight(28)
        self.save.clicked.connect(self.submit)
        self.cancel = QtWidgets.QPushButton("Cancel")
        self.cancel.setObjectName("brand_sso_cancel")
        self.cancel.setMinimumHeight(28)
        self.cancel.clicked.connect(self.end)
        fr.addWidget(self.save)
        fr.addWidget(self.cancel)
        fr.addStretch(1)
        fl.addLayout(fr)
        lay.addWidget(self.form)
        self.form.setVisible(False)
        self.msg = QtWidgets.QLabel("")
        self.msg.setObjectName("brand_sso_msg")
        self.msg.setWordWrap(True)
        lay.addWidget(self.msg)

    # ── what is on screen ────────────────────────────────────────────────────────────
    def show_status(self, st: "mesh_sso.SsoStatus") -> None:
        """Render a status (or its failure). Also decides which buttons make sense."""
        try:
            if not st.ok:
                self.summary.setStyleSheet(_WARN)
                self.summary.setText(html.escape(st.message))
                return
            self.summary.setStyleSheet("")
            self.summary.setText("<br>".join(html.escape(l) for l in mesh_sso.describe(st)))
            for kind, (add, off) in self.buttons.items():
                p = st.state(kind)
                add.setText(f"{'Change' if p.configured else 'Set up'} "
                            f"{mesh_sso.KIND_WORDS[kind]} …")
                off.setEnabled(p.configured)
        except Exception:                       # noqa: BLE001
            _swallowed("show_status")

    def set_enabled_for_target(self, on: bool) -> None:
        for add, off in self.buttons.values():
            add.setEnabled(on)
            if not on:
                off.setEnabled(False)
        # NOT end(): "off" also means "a request is in flight", and a refused one must
        # leave the form (and the client id) as it was for the operator to fix.

    # ── actions ──────────────────────────────────────────────────────────────────────
    def refresh(self) -> None:
        try:
            target, _why = self._target()
            if target is None:
                return
            gd = self._gd()
            door, ca = mesh_sso.local_front_door(gd)
            self._run(lambda: mesh_sso.status(target, gd, front_door=door, cafile=ca),
                      self.show_status,
                      "")
        except Exception:                       # noqa: BLE001
            _swallowed("refresh")

    def begin(self, kind: str) -> None:
        """Open the inline form for ``kind``."""
        try:
            self._editing = kind
            words = mesh_sso.KIND_WORDS[kind]
            console = {"google": "the Google Cloud console (APIs & Services > Credentials "
                                 "> OAuth client ID, type Web application)",
                       "discord": "the Discord developer portal (your application > "
                                  "OAuth2)"}[kind]
            self.form_help.setText(
                f"Create the app in {console}, and set its authorized redirect URL to this "
                "mesh's sign-in address followed by /callback. Then paste its client id "
                "and client secret here. The secret is hidden, is sent only to the "
                "sign-in service on this computer, and is not kept by the Studio.")
            self.save.setText(f"Turn {words} on")
            self.client_id.clear()
            self.client_secret.clear()
            self.msg.setText("")
            self.form.setVisible(True)
            self.client_id.setFocus()
        except Exception:                       # noqa: BLE001
            _swallowed("begin")

    def end(self) -> None:
        self._editing = ""
        self.client_secret.clear()
        self.client_id.clear()
        self.form.setVisible(False)

    def submit(self) -> None:
        try:
            kind = self._editing
            target, why = self._target()
            if not kind:
                return
            if target is None:
                self.msg.setStyleSheet(_WARN)
                self.msg.setText(why)
                return
            cid, secret = self.client_id.text().strip(), self.client_secret.text()
            problem = mesh_sso.credentials_problem(cid, secret)
            if problem:
                self.msg.setStyleSheet(_WARN)
                self.msg.setText("Not turned on: " + problem)
                return
            signup = self.allow_signup.isChecked()
            gd = self._gd()
            self.client_secret.clear()      # gone from the screen the moment it is sent
            self.msg.setStyleSheet("")
            self.msg.setText("")

            def done(st, _kind=kind):
                self.msg.setStyleSheet("" if st.ok else _WARN)
                self.msg.setText(html.escape(st.message))
                if st.ok:
                    self.end()
                if st.providers:
                    self.show_status(st)

            self._run(lambda: mesh_sso.enable_provider(target, gd, kind, cid, secret,
                                                       allow_signup=signup),
                      done, f"Turning {mesh_sso.KIND_WORDS[kind]} on …")
        except Exception:                       # noqa: BLE001
            _swallowed("submit")

    def turn_off(self, kind: str) -> None:
        try:
            target, why = self._target()
            if target is None:
                self.msg.setStyleSheet(_WARN)
                self.msg.setText(why)
                return
            gd = self._gd()

            def done(st):
                self.msg.setStyleSheet("" if st.ok else _WARN)
                self.msg.setText(html.escape(st.message))
                if st.providers:
                    self.show_status(st)

            self._run(lambda: mesh_sso.disable_provider(target, gd, kind), done,
                      f"Turning {mesh_sso.KIND_WORDS[kind]} off …")
        except Exception:                       # noqa: BLE001
            _swallowed("turn_off")
