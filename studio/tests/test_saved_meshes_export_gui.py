"""Saved meshes widget: encrypted export and import, inline. Every secret is made up."""
from __future__ import annotations

import json
import os
import stat

import pytest

from hugmesh_studio.core import mesh_export, vaults
from hugmesh_studio.core import saved_meshes as sm
try:                                    # the Qt-free pytest job has no binding: skip, don't error
    from hugmesh_studio.gui.qt import QtWidgets
except ImportError:                     # pragma: no cover - exercised only without Qt
    QtWidgets = None

pytestmark = pytest.mark.skipif(
    QtWidgets is None or bool(mesh_export.unavailable_reason()),
    reason="needs a Qt binding and python-cryptography>=47")
PW = "correct horse battery"


@pytest.fixture(scope="module")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-tests"]))


@pytest.fixture
def widget(qapp, tmp_path, monkeypatch):
    from hugmesh_studio.gui.pages._saved_meshes_widget import SavedMeshesWidget
    monkeypatch.setattr(vaults, "list_volumes", lambda *a, **k: [])
    gen = tmp_path / "gen"
    (gen / "keys-out").mkdir(parents=True)
    (gen / "keys-out" / "unseal.key").write_text("FAKE-UNSEAL")
    rec = sm.SavedMesh(id="20261209-000000-abcdef", label="mine",
                       config={"domains": [], "auth_key": ""})
    assert sm.save(rec)
    w = SavedMeshesWidget(None)
    w.generator_dir = str(gen)
    w.auth_key_provider = lambda: "tskey-FAKE"
    w.refresh()
    w.table.selectRow(0)
    qapp.processEvents()
    yield w
    w.deleteLater()


def _fill(w, tmp_path, key=""):
    w.xfer_path.setText(str(tmp_path / "out.hugmesh-mesh"))
    w.xfer_pass.setText(PW)
    w.xfer_key.setText(key)


def test_export_writes_an_owner_only_sealed_file_and_refuses_to_overwrite(widget, tmp_path):
    _fill(widget, tmp_path)
    widget._export()
    out = tmp_path / "out.hugmesh-mesh"
    assert out.is_file() and stat.S_IMODE(out.stat().st_mode) == 0o600
    text = out.read_text()
    assert "FAKE-UNSEAL" not in text and "tskey-FAKE" not in text
    assert "Wrote" in widget.xfer_note.text()
    widget._export()
    assert "already exists" in widget.xfer_note.text()


def test_export_says_why_not_for_a_short_passphrase_or_no_selection(widget, tmp_path):
    _fill(widget, tmp_path)
    widget.xfer_pass.setText("short")
    widget._export()
    assert "at least 12" in widget.xfer_note.text() and not (tmp_path / "out.hugmesh-mesh").exists()
    widget.table.clearSelection()
    widget._export()
    assert "Select a saved mesh" in widget.xfer_note.text()


def test_the_post_quantum_key_pair_round_trips_through_export_and_import(widget, tmp_path):
    widget.xfer_path.setText(str(tmp_path / "out.hugmesh-mesh"))
    widget._new_keypair()
    priv, pub = tmp_path / "out.hugmesh-key", tmp_path / "out.hugmesh-pub"
    assert stat.S_IMODE(priv.stat().st_mode) == 0o600 and pub.is_file()
    assert widget.xfer_key.text() == str(pub)
    widget.xfer_pass.setText(PW)
    widget._export()
    assert "post-quantum key required" in widget.xfer_note.text()
    got = []
    widget.auth_key_imported.connect(got.append)
    widget.xfer_key.setText(str(priv))
    widget._import()
    assert "Imported as" in widget.xfer_note.text(), widget.xfer_note.text()
    assert got == ["tskey-FAKE"]
    recs, _bad = sm.scan()
    assert len(recs) == 2 and len({r.id for r in recs}) == 2
    new = next(r for r in recs if r.id != "20261209-000000-abcdef")
    assert "auth_key" not in json.dumps(new.to_dict()) or new.config.get("auth_key", "") == ""
    # the restored key file is owner-only and under the records folder
    restored = [os.path.join(d, f) for d, _s, fs in os.walk(os.path.join(sm.meshes_dir(), "imported-secrets"))
                for f in fs]
    assert restored and all(stat.S_IMODE(os.stat(p).st_mode) == 0o600 for p in restored)


def test_import_without_the_private_key_or_with_a_wrong_passphrase_says_so(widget, tmp_path):
    widget.xfer_path.setText(str(tmp_path / "out.hugmesh-mesh"))
    widget._new_keypair()
    widget.xfer_pass.setText(PW)
    widget._export()
    widget.xfer_key.setText("")
    widget._import()
    assert "private key" in widget.xfer_note.text()
    widget.xfer_key.setText(str(tmp_path / "out.hugmesh-key"))
    widget.xfer_pass.setText(PW + "x")
    widget._import()
    assert "cannot be opened" in widget.xfer_note.text()
