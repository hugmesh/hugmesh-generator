"""The "Go live…" dialog for a Docker mesh (core/docker_golive.py).

Asks for the three things the stack's tunnel needs and nothing else: which of the
mesh's domains to publish, the Cloudflare tunnel token (pasted once, stored owner-only
by core.docker_golive.save_token, never shown again), and the operator's own statement
that the mesh holds no test accounts with known passwords or sits behind an access
policy. "Go live" stays disabled until a domain is ticked, a token is there and the
statement is ticked. The dialog only COLLECTS: the page runs the command off-thread
and shows the script's own words (its refusals name their fix).
"""
from __future__ import annotations

from ..qt import QtCore, QtWidgets, Signal

from ...core import docker_golive

STATEMENT = ("This mesh holds no test accounts with known passwords (it was started "
             "as prod), or an access policy such as Cloudflare Access gates these "
             "names.")


class DockerGoLiveDialog(QtWidgets.QDialog):
    def __init__(self, generator_dir, domains, *, is_prod: bool, parent=None,
                 lane: str = "stack", https_port: int | None = None):
        super().__init__(parent)
        self.setObjectName("docker_golive_dialog")
        self.lane = lane
        which = "Docker mesh" if lane == "stack" else "DevOps (Kubernetes) mesh"
        self.setWindowTitle(f"Go live: publish this {which}")
        self.generator_dir = generator_dir
        lay = QtWidgets.QVBoxLayout(self)
        port = docker_golive.KIND_HTTPS_PORT if lane == "kind" else https_port
        origin = f"https://127.0.0.1:{port}" if port else "https://127.0.0.1 on the mesh's HTTPS port"
        intro = QtWidgets.QLabel(
            f"A Cloudflare tunnel publishes the running {which}'s front door (on this "
            f"computer) at the names you tick. Paste the tunnel's token, press Test token, "
            f"then Go live. In the Cloudflare dashboard, each name's origin is {origin} "
            f"with No TLS Verify. Taking it offline later stops the tunnel; the token is kept.")
        intro.setWordWrap(True)
        lay.addWidget(intro)

        box = QtWidgets.QGroupBox("Names to publish")
        bl = QtWidgets.QVBoxLayout(box)
        self.domain_boxes: dict[str, QtWidgets.QCheckBox] = {}
        for d in docker_golive.clean_domains(domains):
            cb = QtWidgets.QCheckBox(d)
            cb.setChecked(True)
            cb.toggled.connect(self._sync)
            bl.addWidget(cb)
            self.domain_boxes[d] = cb
        if not self.domain_boxes:
            none = QtWidgets.QLabel("This mesh has no domain to publish yet: set one on "
                                    "the Domains step first.")
            none.setWordWrap(True)
            bl.addWidget(none)
        lay.addWidget(box)

        tok = QtWidgets.QGroupBox("Tunnel token")
        tl = QtWidgets.QVBoxLayout(tok)
        self.token_have = docker_golive.has_token(generator_dir)
        self.token_note = QtWidgets.QLabel(
            "A token is already saved for this mesh. Paste a new one only to replace it."
            if self.token_have else
            "Paste the token Cloudflare shows for the tunnel. It is saved owner-only "
            "on this computer and never shown again.")
        self.token_note.setWordWrap(True)
        tl.addWidget(self.token_note)
        self.token = QtWidgets.QLineEdit()
        self.token.setObjectName("docker_golive_token")
        self.token.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
        self.token.setPlaceholderText("eyJ… (from Zero Trust → Networks → Tunnels)")
        self.token.textChanged.connect(self._sync)
        self.token.textChanged.connect(lambda *_: self.token_result.setVisible(False))
        trow = QtWidgets.QHBoxLayout()
        trow.addWidget(self.token, 1)
        self.test_btn = QtWidgets.QPushButton("Test token")
        self.test_btn.setObjectName("docker_golive_test_token")
        self.test_btn.setToolTip("Read the token here, on this computer (nothing is sent), "
                                 "and say which tunnel it is for.")
        self.test_btn.clicked.connect(self._test_token)
        trow.addWidget(self.test_btn)
        tl.addLayout(trow)
        self.token_result = QtWidgets.QLabel("")
        self.token_result.setObjectName("docker_golive_token_result")
        self.token_result.setWordWrap(True)
        self.token_result.setVisible(False)
        tl.addWidget(self.token_result)
        lay.addWidget(tok)

        self.statement = QtWidgets.QCheckBox(STATEMENT)
        self.statement.setObjectName("docker_golive_statement")
        self.statement.toggled.connect(self._sync)
        lay.addWidget(self.statement)
        if not is_prod:
            warn = QtWidgets.QLabel(
                "This mesh was started as a TEST mesh, which seeds accounts with known "
                "passwords. Only go live behind an access policy.")
            warn.setWordWrap(True)
            warn.setStyleSheet("color: #c62828;")
            lay.addWidget(warn)

        self.err = QtWidgets.QLabel("")
        self.err.setWordWrap(True)
        self.err.setStyleSheet("color: #c62828;")
        self.err.setVisible(False)
        lay.addWidget(self.err)

        bb = QtWidgets.QDialogButtonBox()
        self.go_btn = bb.addButton("Go live", QtWidgets.QDialogButtonBox.ButtonRole.AcceptRole)
        self.go_btn.setObjectName("docker_golive_go")
        bb.addButton(QtWidgets.QDialogButtonBox.StandardButton.Cancel)
        bb.accepted.connect(self._accept)
        bb.rejected.connect(self.reject)
        lay.addWidget(bb)
        self._sync()

    def _test_token(self) -> bool:
        """Say whether the typed token (or the saved one, when nothing is typed) reads as
        a tunnel token, in green or red under the field. Returns the answer."""
        typed = self.token.text().strip()
        ok, msg = (docker_golive.check_token(typed) if typed
                   else docker_golive.saved_token_check(self.generator_dir))
        self.token_result.setText(msg)
        self.token_result.setStyleSheet("color: #2e7d32;" if ok else "color: #c62828;")
        self.token_result.setVisible(True)
        return ok

    def chosen_domains(self) -> tuple[str, ...]:
        return tuple(d for d, cb in self.domain_boxes.items() if cb.isChecked())

    def _sync(self, *_a) -> None:
        ready = (bool(self.chosen_domains()) and self.statement.isChecked()
                 and (self.token_have or bool(self.token.text().strip())))
        self.go_btn.setEnabled(ready)

    def _accept(self) -> None:
        if self.token.text().strip() and not self._test_token():
            return          # a value that is not a tunnel token is said, not saved
        if self.token.text().strip():
            try:
                docker_golive.save_token(self.generator_dir, self.token.text())
            except (ValueError, OSError) as e:
                self.err.setText(str(e) if isinstance(e, ValueError)
                                 else f"Could not save the token: {e.strerror or e}")
                self.err.setVisible(True)
                return
            self.token.clear()
            self.token_have = True
        self.accept()


#: Workers in flight, held HERE rather than by the page: a page closed (or a test's
#: page deleted) while `docker` still answers must not destroy a running QThread
#: ("QThread: Destroyed while thread is still running" aborts the process). Each one
#: leaves the set when it finishes; at exit the stragglers get a short wait.
_IN_FLIGHT: set = set()


def keep(worker: QtCore.QThread) -> QtCore.QThread:
    finished = getattr(worker, "finished", None)
    if finished is None:  # not a thread (a stand-in): nothing to outlive the page
        return worker
    _IN_FLIGHT.add(worker)
    finished.connect(lambda w=worker: _IN_FLIGHT.discard(w))
    return worker


def _wait_all() -> None:  # pragma: no cover - interpreter exit
    for w in list(_IN_FLIGHT):
        try:
            w.wait(5000)
        except RuntimeError:
            pass


import atexit as _atexit  # noqa: E402
_atexit.register(_wait_all)


class TunnelWorker(QtCore.QThread):
    """Runs one tunnel command (up / down / status) off the UI thread."""
    done = Signal(int, str)

    def __init__(self, generator_dir, argv, env, parent=None, *, timeout: float = 180.0):
        super().__init__(parent)
        self.generator_dir, self.argv, self.env, self.timeout = generator_dir, argv, env, timeout

    def run(self):  # pragma: no cover - exercised through the page tests with a stub
        import subprocess
        try:
            r = subprocess.run(self.argv, cwd=str(self.generator_dir), env=self.env,
                               capture_output=True, text=True, timeout=self.timeout)
            self.done.emit(r.returncode, ((r.stdout or "") + (r.stderr or "")).strip())
        except subprocess.TimeoutExpired:
            self.done.emit(124, "The tunnel command did not finish in time.")
        except Exception as e:                  # noqa: BLE001
            self.done.emit(1, f"The tunnel command could not run: {type(e).__name__}")


class StateWorker(QtCore.QThread):
    done = Signal(object)

    def __init__(self, generator_dir, https_port, parent=None, *, lane: str = "stack"):
        super().__init__(parent)
        self.generator_dir, self.https_port, self.lane = generator_dir, https_port, lane

    def run(self):
        self.done.emit(docker_golive.read_state(self.generator_dir,
                                                https_port=self.https_port, lane=self.lane))
