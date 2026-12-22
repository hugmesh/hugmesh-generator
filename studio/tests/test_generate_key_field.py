"""Every tailnet auth-key box has a Generate button that mints a real key from the headscale here
(the operator's ask, 2026-12-21). Offscreen; the docker mint is stubbed, never run."""
from __future__ import annotations

import os
import sys
import pathlib

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
# the no-Qt pytest job collects every file: skip, never a collection error
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")

import pytest                                        # noqa: E402

# CI's Qt-free leg has no binding: skip there, as the other GUI test files do
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding (PySide6/PyQt6) installed")
from hugmesh_studio.gui.qt import QtWidgets          # noqa: E402
from hugmesh_studio.gui.pages import _generate_key as gk   # noqa: E402
from hugmesh_studio.core import mesh_token           # noqa: E402

_app = QtWidgets.QApplication.instance() or QtWidgets.QApplication([])


def _wait(field):
    for _ in range(200):
        _app.processEvents()
        if field._worker is None:
            return
        field._worker.wait(50)
    raise AssertionError("mint did not finish")


def _field():
    edit = QtWidgets.QLineEdit()
    edit.setEchoMode(QtWidgets.QLineEdit.EchoMode.Password)
    return gk.GenerateKeyField(edit, "t")


def test_generate_fills_the_box_and_never_puts_the_key_in_the_note(monkeypatch):
    monkeypatch.setattr(gk.overlay_key, "mint", lambda runner=None: ("k" * 40, "headscale-1"))
    f = _field()
    assert f.generate() is True
    _wait(f)
    assert f.edit.text() == "k" * 40
    assert "k" * 40 not in f.note.text() and "headscale-1" in f.note.text()
    assert f.button.isEnabled()


def test_no_headscale_says_where_a_key_comes_from(monkeypatch):
    def boom(runner=None):
        raise mesh_token.TokenError("none", "No running headscale container found")
    monkeypatch.setattr(gk.overlay_key, "mint", boom)
    f = _field()
    f.generate()
    _wait(f)
    assert f.edit.text() == ""
    assert "tailnet's admin page" in f.note.text()


def test_a_second_click_while_minting_is_refused(monkeypatch):
    import threading
    gate = threading.Event()
    monkeypatch.setattr(gk.overlay_key, "mint", lambda runner=None: (gate.wait(5), ("x" * 20, "c"))[1])
    f = _field()
    assert f.generate() is True
    assert f.generate() is False
    gate.set()
    _wait(f)


def test_the_show_box_toggles_the_echo_mode():
    f = _field()
    f.show_box.setChecked(True)
    assert f.edit.echoMode() == QtWidgets.QLineEdit.EchoMode.Normal
    f.show_box.setChecked(False)
    assert f.edit.echoMode() == QtWidgets.QLineEdit.EchoMode.Password
