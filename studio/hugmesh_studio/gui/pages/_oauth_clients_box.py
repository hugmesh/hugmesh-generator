"""Google and Discord app credentials for the mesh's START, kept in Vault (never in a file).

A box inside the Users tab (``_people_tab.PeopleTab``). user-bff lists a provider on the web
login only when its app id AND secret are set when the mesh starts (hugmesh-generator#1107).
Type them here once: they go to Vault (``core/oauth_clients``) and the fields are emptied the
moment they are sent. The secret field is masked; the secret is never echoed, logged or kept
here. When Vault cannot be reached the box says why and stores nothing (there is no file
fallback). Works with the mesh stopped, which is when these are needed.

No modal anywhere; every refusal is a line under the control that caused it; slots never
raise. Vault calls run on the people tab's one worker (``run``).
"""
from __future__ import annotations

import html
import sys
import traceback

from ..qt import QtWidgets
from ...core import oauth_clients

__all__ = ["OAuthClientsBox"]

_MUTED = "color: gray;"
_WARN = "color: #a65d00;"
_WORDS = {"google": "Google", "discord": "Discord"}


def _swallowed(where: str) -> None:
    try:
        sys.stderr.write(f"[oauth clients box] {where} raised and was swallowed:\n"
                         f"{traceback.format_exc()}")
    except Exception:                           # noqa: BLE001
        pass


class OAuthClientsBox(QtWidgets.QGroupBox):
    """``run(fn, done, busy_text)`` runs ``fn`` off the GUI thread and calls ``done(result)``
    on it (PeopleTab._run)."""

    def __init__(self, run, busy=lambda: False, parent=None):
        super().__init__("Google and Discord app credentials (kept in Vault)", parent)
        self.setObjectName("brand_oauth_box")
        self._run, self._busy = run, busy
        lay = QtWidgets.QVBoxLayout(self)
        self.summary = QtWidgets.QLabel(
            "Needed when the mesh starts, for each domain that offers Google or Discord. They go "
            "to Vault, never to a file or this mesh's saved settings.")
        self.summary.setObjectName("brand_oauth_summary")
        self.summary.setWordWrap(True)
        self.summary.setStyleSheet(_MUTED)
        lay.addWidget(self.summary)
        row = QtWidgets.QHBoxLayout()
        row.setContentsMargins(0, 0, 0, 0)
        self.provider = QtWidgets.QComboBox()
        self.provider.setObjectName("brand_oauth_provider")
        self.provider.setAccessibleName("Provider")
        for p in oauth_clients.PROVIDERS:
            self.provider.addItem(_WORDS[p], p)
        row.addWidget(self.provider)
        self.client_id = QtWidgets.QLineEdit()
        self.client_id.setObjectName("brand_oauth_client_id")
        self.client_id.setPlaceholderText("app id (client id)")
        self.client_id.setAccessibleName("App id")
        row.addWidget(self.client_id, 1)
        lay.addLayout(row)
        self.client_secret = QtWidgets.QLineEdit()
        self.client_secret.setObjectName("brand_oauth_client_secret")
        self.client_secret.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.client_secret.setPlaceholderText("app secret (hidden)")
        self.client_secret.setAccessibleName("App secret")
        lay.addWidget(self.client_secret)
        br = QtWidgets.QHBoxLayout()
        br.setContentsMargins(0, 0, 0, 0)
        self.save_btn = QtWidgets.QPushButton("Save to Vault")
        self.save_btn.setObjectName("brand_oauth_save")
        self.save_btn.setMinimumHeight(28)
        self.save_btn.clicked.connect(self.submit)
        self.check_btn = QtWidgets.QPushButton("What is stored?")
        self.check_btn.setObjectName("brand_oauth_check")
        self.check_btn.setMinimumHeight(28)
        self.check_btn.clicked.connect(self.refresh)
        br.addWidget(self.save_btn)
        br.addWidget(self.check_btn)
        br.addStretch(1)
        lay.addLayout(br)
        self.msg = QtWidgets.QLabel("")
        self.msg.setObjectName("brand_oauth_msg")
        self.msg.setWordWrap(True)
        lay.addWidget(self.msg)

    def _say(self, text: str, warn: bool = False) -> None:
        self.msg.setStyleSheet(_WARN if warn else "")
        self.msg.setText(html.escape(text))

    def submit(self) -> None:
        """Validate, EMPTY the secret field, then store on the worker."""
        try:
            if self._busy():
                self._say("Something else is talking to the mesh. Try again in a moment.", warn=True)
                return                          # nothing cleared: the values are still here
            kind = self.provider.currentData()
            cid, sec = self.client_id.text(), self.client_secret.text()
            try:
                oauth_clients.check(kind, cid, sec)
            except oauth_clients.OAuthClientError as e:
                self._say(str(e), warn=True)
                return
            self.client_secret.clear()          # gone from the window the moment it is sent
            self.client_id.clear()

            def work(k=kind, i=cid, s=sec):
                try:
                    oauth_clients.save(k, i, s)
                    return ""
                except oauth_clients.OAuthClientError as e:
                    return str(e)
                except Exception as e:          # noqa: BLE001 - the reason only, never a value
                    return f"Not saved: {type(e).__name__}."

            def done(err, k=kind):
                self._say(err or f"{_WORDS[k]} app credentials are in Vault. They take effect "
                                 "the next time the mesh starts.", warn=bool(err))

            self._say("Saving to Vault …")
            self._run(work, done, "")
        except Exception:                       # noqa: BLE001
            _swallowed("submit")

    def refresh(self) -> None:
        try:
            if self._busy():
                self._say("Something else is talking to the mesh. Try again in a moment.", warn=True)
                return
            def work():
                try:
                    return oauth_clients.status()
                except Exception as e:          # noqa: BLE001
                    return ({}, f"Vault did not answer ({type(e).__name__})")

            def done(res):
                have, why = res
                lines = [f"{_WORDS[p]}: {'in Vault' if have.get(p) else 'nothing stored'}"
                         for p in oauth_clients.PROVIDERS]
                if why:
                    lines.append(f"Vault: {why}")
                self._say("  ·  ".join(lines), warn=bool(why))

            self._say("Asking Vault …")
            self._run(work, done, "")
        except Exception:                       # noqa: BLE001
            _swallowed("refresh")
