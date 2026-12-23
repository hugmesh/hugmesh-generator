"""The first page fixes a missing or stopped Docker on Windows, not just describes it."""
from __future__ import annotations

import dataclasses
import os
import time

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")

from hugmesh_studio.core import docker_desktop, platform_info as pi, windows_setup as ws  # noqa: E402
from hugmesh_studio.gui import windows_setup_dialog as wsd                 # noqa: E402
from hugmesh_studio.gui.pages import welcome                              # noqa: E402
from hugmesh_studio.gui.qt import QtWidgets                               # noqa: E402

DOWN = pi.HostInfo(os="windows", is_gentoo=False, has_docker=False, has_bash=False,
                   has_kvm=False, is_root=False, builder_image="b", docker_state=pi.DOCKER_DOWN)
READY = dataclasses.replace(DOWN, has_docker=True, docker_state=pi.DOCKER_OK)
MISSING = dataclasses.replace(DOWN, docker_state=pi.DOCKER_MISSING)


@pytest.fixture(scope="module")
def qapp():
    return QtWidgets.QApplication.instance() or QtWidgets.QApplication(["t"])


class Wiz:
    generator_dir = "."

    def __init__(self, host):
        self.host = host


@pytest.fixture
def page(qapp, monkeypatch, tmp_path):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path))
    monkeypatch.setenv("HUGMESH_STUDIO_NO_ELEVATION", "1")
    monkeypatch.setattr(docker_desktop, "desktop_exe", lambda *a, **k: "dd.exe")
    made = []

    def make(host):
        made.append(welcome.WelcomePage(Wiz(host)))
        return made[-1]
    yield make
    for p in made:
        _wait(qapp, lambda: p._host_work is None)
        p.deleteLater()


def _wait(qapp, done, timeout=20):
    end = time.monotonic() + timeout
    while not done():
        assert time.monotonic() < end, "timed out"
        qapp.processEvents()
        time.sleep(0.01)


def test_a_stopped_docker_is_started_and_the_studio_sees_it_without_a_restart(
        qapp, page, monkeypatch):
    started = []
    monkeypatch.setattr(docker_desktop, "start_and_wait",
                        lambda exe, cancelled: started.append(exe) or "")
    monkeypatch.setattr(pi, "detect", lambda: READY)
    p = page(DOWN)
    assert not p.docker_row.isHidden() and p.docker_fix_btn.text() == "Start Docker Desktop"
    assert "Start Docker Desktop below" in p.info.text()
    p.docker_fix_btn.click()
    assert not p.docker_fix_btn.isEnabled() and "Starting Docker" in p.docker_note.text()
    _wait(qapp, lambda: p.docker_row.isHidden())
    assert started == ["dd.exe"]
    assert p.wiz.host.default_backend == "docker"
    assert "Build backend: <b>docker</b>" in p.info.text()


def test_a_docker_that_does_not_start_says_why_and_can_be_tried_again(qapp, page, monkeypatch):
    monkeypatch.setattr(docker_desktop, "start_and_wait", lambda exe, cancelled: "It broke.")
    monkeypatch.setattr(pi, "detect", lambda: DOWN)
    p = page(DOWN)
    p.docker_fix_btn.click()
    _wait(qapp, lambda: p.docker_note.text() == "It broke.")
    assert p.docker_fix_btn.isEnabled() and not p.docker_row.isHidden()


def test_check_again_asks_again(qapp, page, monkeypatch):
    monkeypatch.setattr(pi, "detect", lambda: READY)
    p = page(DOWN)
    p.docker_check_btn.click()
    _wait(qapp, lambda: p.docker_row.isHidden())
    assert p.wiz.host is READY


def test_a_missing_docker_opens_the_setup_window_then_checks_again(qapp, page, monkeypatch):
    refreshed = []
    monkeypatch.setattr(ws, "probe_virtualization", lambda: ws.VirtFacts(hypervisor=True))
    monkeypatch.setattr(ws, "detect", lambda f: {})
    monkeypatch.setattr(ws, "refresh_path", lambda: refreshed.append(1))
    monkeypatch.setattr(pi, "detect", lambda: READY)
    p = page(MISSING)
    assert p.docker_fix_btn.text() == welcome.SET_UP_PC
    assert "restart the Studio" not in p.info.text()
    p.docker_fix_btn.click()
    _wait(qapp, lambda: p._setup_dialog is not None)
    assert isinstance(p._setup_dialog, wsd.WindowsSetupDialog)
    p._setup_dialog.reject()
    _wait(qapp, lambda: p.docker_row.isHidden())
    assert refreshed and p.wiz.host is READY


@pytest.mark.parametrize("host", [
    READY, dataclasses.replace(DOWN, os="linux"), dataclasses.replace(DOWN, os="darwin")])
def test_the_buttons_are_only_for_windows_without_docker(page, host):
    assert page(host).docker_row.isHidden()
