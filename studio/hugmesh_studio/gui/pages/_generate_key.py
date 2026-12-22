"""A "Generate" button for a tailnet/headscale auth-key field.

A tailnet pre-auth key cannot be made up locally: it has to come from the control server, so the
button asks the headscale running in Docker on this computer (core.overlay_key.mint, the same
mint the token dialog and the bring-up step use) for a single-use key and fills the field. With no
headscale running it says where a key comes from instead, inline (no dialog). The docker call runs
on a worker thread so the window never blocks, and the key is never logged or put in the note.
"""
from __future__ import annotations

from ..qt import QtCore, QtWidgets, Signal
from ...core import mesh_token, overlay_key

NO_HEADSCALE_NOTE = (
    "No headscale is running on this computer to make a key. Get one from your "
    "tailnet's admin page (Tailscale: Settings → Keys; headscale: headscale preauthkeys "
    "create) and paste it here.")


class _MintWorker(QtCore.QThread):
    done = Signal(str, str, str)      # key, container, error

    def run(self):
        try:
            key, container = overlay_key.mint()
            self.done.emit(key, container, "")
        except mesh_token.TokenError as e:
            self.done.emit("", "", str(e))
        except Exception as e:                   # noqa: BLE001 - shown inline, never raised
            self.done.emit("", "", f"{type(e).__name__}: {e}")


class GenerateKeyField(QtWidgets.QWidget):
    """``edit`` + a Generate button + a one-line note under them."""

    def __init__(self, edit: QtWidgets.QLineEdit, name: str, parent=None):
        super().__init__(parent)
        self.edit = edit
        self._worker = None
        outer = QtWidgets.QVBoxLayout(self)
        outer.setContentsMargins(0, 0, 0, 0)
        row = QtWidgets.QHBoxLayout()
        row.setContentsMargins(0, 0, 0, 0)
        row.addWidget(edit, 1)
        self.button = QtWidgets.QPushButton("Generate")
        self.button.setObjectName(f"{name}_generate_key")
        self.button.setToolTip(
            "Make a single-use pre-auth key in the headscale running in Docker on this "
            f"computer (valid {overlay_key.HOURS} hours) and put it in the box. A tailnet "
            "key cannot be made up: without a headscale here, get one from your tailnet's "
            "admin page.")
        self.button.clicked.connect(self.generate)
        row.addWidget(self.button)
        self.show_box = QtWidgets.QCheckBox("Show")
        self.show_box.setObjectName(f"{name}_show_key")
        self.show_box.toggled.connect(lambda on: edit.setEchoMode(
            QtWidgets.QLineEdit.EchoMode.Normal if on
            else QtWidgets.QLineEdit.EchoMode.Password))
        row.addWidget(self.show_box)
        outer.addLayout(row)
        self.note = QtWidgets.QLabel("")
        self.note.setObjectName(f"{name}_generate_note")
        self.note.setWordWrap(True)
        self.note.setVisible(False)
        outer.addWidget(self.note)

    def generate(self) -> bool:
        """Start minting; False when one is already running."""
        if self._worker is not None:
            return False
        self.button.setEnabled(False)
        self._say("Asking the headscale on this computer for a key…", "gray")
        self._worker = _MintWorker()
        self._worker.done.connect(self._done)
        self._worker.start()
        return True

    def _done(self, key: str, container: str, err: str) -> None:
        w, self._worker = self._worker, None
        if w is not None:
            w.wait(2000)
            w.deleteLater()
        self.button.setEnabled(True)
        if key:
            self.edit.setText(key)
            self._say(f"Made a single-use key in {container}, valid for "
                      f"{overlay_key.HOURS} hours. Tick Show to see it.", "gray")
        else:
            self._say(NO_HEADSCALE_NOTE if "No running headscale container" in err
                      else f"No key was made: {err}", "#c62828")

    def _say(self, text: str, colour: str) -> None:
        self.note.setStyleSheet(f"color: {colour};")
        self.note.setText(text)
        self.note.setVisible(True)
