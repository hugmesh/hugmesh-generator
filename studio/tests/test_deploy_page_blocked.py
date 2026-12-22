"""Cloud deploy says at the TOP of its page why it cannot run on this PC."""
from __future__ import annotations

import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")

from hugmesh_studio.core.cloud_deploy import CloudDeploy     # noqa: E402
from hugmesh_studio.gui.pages.deploy import DeployPage       # noqa: E402
from hugmesh_studio.gui.qt import QtWidgets                  # noqa: E402


class Wiz:
    generator_dir = "."


@pytest.fixture(scope="module")
def qapp():
    return QtWidgets.QApplication.instance() or QtWidgets.QApplication(["t"])


def test_the_reason_is_above_the_form(qapp, monkeypatch):
    monkeypatch.setattr(CloudDeploy, "available", lambda self: (False, "Needs WSL2."))
    page = DeployPage(Wiz())
    page.resize(740, 700)
    page.show()
    qapp.processEvents()
    assert page.blocked.isVisible() and page.blocked.text() == "Needs WSL2."
    origin = page.blocked.rect().topLeft()
    assert page.blocked.mapTo(page, origin).y() < page.provider.mapTo(page, origin).y()
    assert "driver present" not in page.provider.currentText()
    page.deleteLater()


def test_nothing_is_said_when_it_can_run(qapp, monkeypatch):
    monkeypatch.setattr(CloudDeploy, "available", lambda self: (True, ""))
    monkeypatch.setattr(CloudDeploy, "providers", lambda self: [])
    page = DeployPage(Wiz())
    assert page.blocked.isHidden() and page.blocked.text() == ""
    assert "is the deploy driver present" in page.provider.currentText()
    page.deleteLater()
