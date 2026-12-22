"""The running mesh's Tor list: a domain's own address can be replaced from there; the
mesh's own address cannot. The renew row asks first and runs the same core call the
brand screen runs (faked here: no docker)."""
import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")

from hugmesh_studio.core import onion_renew                              # noqa: E402
from hugmesh_studio.core.mesh_monitor import OnionDoor                   # noqa: E402
from hugmesh_studio.gui.pages._mesh_monitor_widget import MeshMonitorWidget  # noqa: E402
from hugmesh_studio.gui.qt import QtWidgets                              # noqa: E402

A = "a" * 56 + ".onion"
B = "b" * 56 + ".onion"


@pytest.fixture(scope="module")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-tests"]))


def _widget(qapp):
    w = MeshMonitorWidget()
    w._paint_onions((OnionDoor("mesh.example", f"https://{A}/", f"https://{A}/login", True),
                     OnionDoor("shop.example", f"https://{B}/", f"https://{B}/login")))
    return w


def _buttons(w, col):
    return [w.onion_grid.itemAtPosition(r, col) for r in range(w.onion_grid.rowCount())]


def test_only_a_domains_own_address_has_a_new_address_button(qapp):
    w = _widget(qapp)
    col4 = _buttons(w, 4)
    assert col4[0] is None, "the mesh's own address must never be replaceable here"
    assert col4[1] is not None and col4[1].widget().text() == "New address…"


def test_the_button_names_the_domain_and_asks_before_doing_anything(qapp):
    calls = []
    w = _widget(qapp)
    w.onion_renew._renew = lambda name, sid="": calls.append(name) or \
        onion_renew.RenewOutcome(True, "ok", A, B)
    w.onion_grid.itemAtPosition(1, 4).widget().click()
    assert w.onion_renew._name == "shop.example"
    assert not w.onion_renew.confirm.isHidden(), "the confirmation sentence is shown"
    assert calls == [], "nothing runs on the first click"
    w.onion_renew.go.click()
    w.onion_renew.wait()
    assert calls == ["shop.example"]


def test_a_renewal_asks_the_table_to_refresh(qapp):
    seen = []
    w = _widget(qapp)
    w.refresh_requested.connect(lambda: seen.append(1))
    w.onion_renew.renewed.emit(B)
    assert seen == [1]
