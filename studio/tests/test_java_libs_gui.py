"""The local-mesh page's "build the Java libraries from source" checkbox drives
LocalMeshBootstrapConfig.java_libs (decision 27, #347). packages is the default."""
import os
import types

import pytest

pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding (PySide6/PyQt6) installed")
from hugmesh_studio.gui.qt import QtWidgets                      # noqa: E402
from hugmesh_studio.gui.pages import localmesh as lm_mod         # noqa: E402

GENERATOR_DIR = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


@pytest.fixture(scope="module")
def qapp():
    return QtWidgets.QApplication.instance() or QtWidgets.QApplication(["hugmesh-studio-java-libs"])


def test_checkbox_drives_java_libs(qapp, tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    page = lm_mod.LocalMeshPage(types.SimpleNamespace(
        generator_dir=GENERATOR_DIR, localmesh_selected=True))
    page.mount_brand()
    assert not page.java_libs_source.isChecked()
    assert page.collect_bootstrap().java_libs == "packages"
    page.java_libs_source.setChecked(True)
    assert page.collect_bootstrap().java_libs == "source"
