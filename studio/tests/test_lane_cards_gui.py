"""The lane cards on the local-mesh page's Actions box (#1571 phase 2), GUI boundary.

Pins:
  * the mesh-level buttons are MOVED onto their lane's card (one button each, no copy):
    Start a mesh… / Stop mesh / Open web UI on Docker compose; Start DevOps lane /
    Halt / Resume / Delete DevOps lane on Kubernetes; Halt and Resume are no longer in
    the running-mesh monitor's footer, and the monitor still arms them;
  * the rest of the old Actions block is in a "More actions" fold, folded by default;
    Cancel is outside the fold;
  * each card's status line and Restart follow the snapshot (Restart greyed with the
    reason when the lane is down, not known, halted, or a verb runs);
  * compose Restart runs `docker restart` per container through the page's verb
    runner; kind Restart is halt then resume, and the resume is not run after a failed
    halt;
  * at the netbook window size every card button is inside its card and on screen
    (CLAUDE.md rule 8), and a picture of the bar is written for a person to look at.

``mesh_monitor.snapshot`` is replaced; nothing here shells docker, kubectl or make.
"""
from __future__ import annotations

import os
import threading
import time
from types import SimpleNamespace

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

pytest.importorskip("hugmesh_studio.gui.qt",
                    reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio.core import local_mesh_bootstrap as lmb              # noqa: E402
from hugmesh_studio.core import mesh_controls as mc                      # noqa: E402
from hugmesh_studio.core import mesh_lanes as ml                         # noqa: E402
from hugmesh_studio.core import mesh_monitor as mm                       # noqa: E402
from hugmesh_studio.core.mesh_node import MeshNode, MeshStatus           # noqa: E402
from hugmesh_studio.gui.pages import localmesh as localmesh_mod          # noqa: E402
from hugmesh_studio.gui.qt import QtCore, QtWidgets                      # noqa: E402

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)
_PROBE_ATTRS = ("_probe", "_node_probe", "_e2e_probe", "_monitor_probe", "_scale_worker")


@pytest.fixture(scope="module")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-tests"]))


def _unit(name, *, lane="compose", ready=True, state="ok", service=""):
    kind = "container" if lane == "compose" else "pod"
    return mm.MeshUnit(lane=lane, namespace="hugmesh-local", name=name, owner="svc",
                       phase="running (healthy)" if ready else "exited (1)",
                       ready=ready, reason="", state=state,
                       control=mm.UnitControl(kind, name, "hugmesh-local",
                                              service=service))


def snap_none():
    return mm.MonitorSnapshot(taken_at="10:00:00",
                              compose=mm.LaneState(False, "not started"),
                              kind=mm.LaneState(False, "no kind cluster"))


def snap_both(*, halted=False):
    return mm.MonitorSnapshot(
        taken_at="10:00:01",
        compose=mm.LaneState(True, "2 container(s)"),
        kind=mm.LaneState(True, "cluster hugmesh-local", halted=halted),
        units=(_unit("hugmesh-local-db-1", service="db"),
               _unit("hugmesh-local-api-1", ready=False, state="failed", service="api"),
               _unit("argocd-server-1", lane="kind")))


class _Stack:
    """A LocalStackNode stand-in: compose status scripted, kind verbs recorded."""
    web_url = "https://localhost:8488"
    plain_web_url = "http://localhost:8088"

    def __init__(self):
        self.running = False
        self.calls: list[str] = []
        self.halt_ok = True

    def status(self):
        return SimpleNamespace(running=self.running,
                               detail="2 container(s)" if self.running else "not started")

    def e2e_ready(self, environment="docker"):
        return ["the local stack is not running — bring it up first."]

    def devops_halt(self, on_line=None, cancel=None):
        self.calls.append("halt")
        return (True, "") if self.halt_ok else (False, "kind-halt.sh exited 5")

    def devops_resume(self, on_line=None, cancel=None):
        self.calls.append("resume")
        return True, ""


class _Fake:
    def __init__(self, first):
        self.answer = first

    def __call__(self, generator_dir, node, **kw):
        return self.answer


@pytest.fixture
def stack(monkeypatch):
    st = _Stack()
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "_stack_node", lambda self: st)
    monkeypatch.setattr(MeshNode, "status",
                        lambda self: MeshStatus(running=False, detail="not started"))
    return st


@pytest.fixture
def fake(monkeypatch):
    f = _Fake(snap_none())
    monkeypatch.setattr(localmesh_mod.mesh_monitor, "snapshot", f)
    return f


@pytest.fixture
def page(qapp, stack, fake, tmp_path):
    p = localmesh_mod.LocalMeshPage(
        SimpleNamespace(generator_dir=str(tmp_path), cfg=SimpleNamespace(),
                        localmesh_selected=True))
    yield p
    p._monitor_timer.stop()
    for name in _PROBE_ATTRS + ("worker",):
        t = getattr(p, name, None)
        if t is not None:
            try:
                t.wait(5000)
            except RuntimeError:
                pass
    qapp.processEvents()
    p.deleteLater()
    qapp.processEvents()


def _wait(qapp, pred, timeout_s=8.0):
    deadline = time.monotonic() + timeout_s
    while not pred() and time.monotonic() < deadline:
        qapp.processEvents()
        time.sleep(0.01)
    qapp.processEvents()
    return pred()


def _settle(qapp, page):
    _wait(qapp, lambda: not any(localmesh_mod.probe_running(page, n)
                                for n in _PROBE_ATTRS), 8.0)
    for _ in range(20):
        qapp.processEvents()


def _card(page, lane):
    return page.lane_bar.cards[lane]


# ── where the buttons are ───────────────────────────────────────────────────────────

def test_each_lanes_buttons_are_moved_onto_its_card(page):
    compose = _card(page, ml.LANE_COMPOSE)
    kind = _card(page, ml.LANE_KIND)
    for btn in (page.boot_start_btn, page.boot_down_btn, page.open_web_btn,
                page.lane_bar.restart_btns[ml.LANE_COMPOSE]):
        assert compose.isAncestorOf(btn), btn.text()
    for btn in (page.devops_up_btn, page.monitor.halt_btn, page.monitor.resume_btn,
                page.devops_down_btn, page.lane_bar.restart_btns[ml.LANE_KIND]):
        assert kind.isAncestorOf(btn), btn.text()
    # the monitor's footer no longer draws Halt / Resume, it still owns them
    assert not page.monitor.footer.isAncestorOf(page.monitor.halt_btn)
    assert not page.monitor.footer.isAncestorOf(page.monitor.resume_btn)
    # one button each: no second "Start a mesh…" anywhere on the page
    starts = [b for b in page.findChildren(QtWidgets.QPushButton)
              if b.text() == "Start a mesh…"]
    assert starts == [page.boot_start_btn]
    # the card order: Start, Stop, Restart all, Open web UI
    lay = compose.buttons
    order = [lay.itemAt(i).widget() for i in range(lay.count())]
    assert order == [page.boot_start_btn, page.boot_down_btn,
                     page.lane_bar.restart_btns[ml.LANE_COMPOSE], page.open_web_btn]
    klay = kind.buttons
    korder = [klay.itemAt(i).widget() for i in range(klay.count())]
    assert korder == [page.devops_up_btn, page.monitor.halt_btn, page.monitor.resume_btn,
                      page.lane_bar.restart_btns[ml.LANE_KIND], page.devops_down_btn]


def test_the_rest_is_in_a_folded_more_actions_drawer_and_cancel_is_not(page):
    drawer = page.more_actions
    assert drawer.is_expanded() is False
    for btn in (page.creds_btn, page.preflight_btn, page.boot_clean_btn,
                page.vaults_btn, page.add_user_btn, page.devops_tools_btn):
        assert drawer.isAncestorOf(btn), btn.text()
    assert not drawer.isAncestorOf(page.cancel_btn)
    assert page.actions_box.isAncestorOf(page.cancel_btn)
    assert page.actions_box.isAncestorOf(page.lane_bar)


# ── what the cards say ──────────────────────────────────────────────────────────────

def test_cards_follow_the_snapshot_and_restart_is_armed_only_when_it_can_run(
        qapp, page, fake, stack):
    page.initializePage()
    _settle(qapp, page)
    compose = _card(page, ml.LANE_COMPOSE)
    assert "Stopped" in compose.status.text()
    r_compose = page.lane_bar.restart_btns[ml.LANE_COMPOSE]
    assert not r_compose.isEnabled()
    assert "nothing to restart" in r_compose.toolTip()
    stack.running = True
    fake.answer = snap_both()
    page._on_monitor(snap_both())
    assert "Running · 1/2 ready" in compose.status.text()
    assert "Running · 1/1 ready" in _card(page, ml.LANE_KIND).status.text()
    assert r_compose.isEnabled()
    assert page.lane_bar.restart_btns[ml.LANE_KIND].isEnabled()
    page._on_monitor(snap_both(halted=True))
    assert "Halted" in _card(page, ml.LANE_KIND).status.text()
    r_kind = page.lane_bar.restart_btns[ml.LANE_KIND]
    assert not r_kind.isEnabled() and "Resume DevOps lane" in r_kind.toolTip()
    # the monitor still arms the moved Halt / Resume
    assert not page.monitor.halt_btn.isEnabled()
    assert page.monitor.resume_btn.isEnabled()


def test_a_running_verb_greys_both_restarts(qapp, page, stack):
    page._on_monitor(snap_both())
    page._running, page._running_label = True, "Stopping the stack"
    page._sync_lane_cards()
    for lane in (ml.LANE_COMPOSE, ml.LANE_KIND):
        btn = page.lane_bar.restart_btns[lane]
        assert not btn.isEnabled() and "Stopping the stack" in btn.toolTip()
    page._running, page._running_label = False, ""


# ── what Restart runs ───────────────────────────────────────────────────────────────

def test_compose_restart_restarts_each_container_through_the_verb_runner(
        qapp, page, stack, monkeypatch):
    ran: list[list[str]] = []
    monkeypatch.setattr(mc, "_run", lambda node, argv, timeout: (ran.append(argv), (0, ""))[1])
    page._on_monitor(snap_both())
    page.lane_bar.restart_btns[ml.LANE_COMPOSE].click()
    assert page._running and page._running_label == "Restarting every container of the stack"
    assert _wait(qapp, lambda: not page._running)
    assert ran == [["docker", "restart", "hugmesh-local-db-1"],
                   ["docker", "restart", "hugmesh-local-api-1"]], ran


def test_kind_restart_is_halt_then_resume(qapp, page, stack):
    page._on_monitor(snap_both())
    page.lane_bar.restart_btns[ml.LANE_KIND].click()
    assert _wait(qapp, lambda: not page._running)
    assert stack.calls == ["halt", "resume"]


def test_a_failed_halt_never_runs_the_resume(qapp, page, stack):
    stack.halt_ok = False
    page._on_monitor(snap_both())
    page._lane_restart(ml.LANE_KIND)
    assert _wait(qapp, lambda: not page._running)
    assert stack.calls == ["halt"]


def test_a_refused_restart_says_why_and_runs_nothing(qapp, page, stack):
    page._on_monitor(snap_none())
    page._lane_restart(ml.LANE_COMPOSE)
    assert not page._running
    assert "Cannot restart the Docker compose lane" in page.status.text()
    page._lane_restart(ml.LANE_DEVICES)             # no Restart on the devices card
    assert not page._running and stack.calls == []


# ── what it looks like ──────────────────────────────────────────────────────────────

def test_at_the_netbook_size_every_card_button_is_in_its_card_and_on_screen(
        qapp, page, tmp_path):
    page._on_monitor(snap_both())
    host = QtWidgets.QWidget()
    lay = QtWidgets.QVBoxLayout(host)
    lay.addWidget(page.take_section("actions", lay, dock=True))
    host.resize(916, 405)                           # the page area at 942x552
    host.show()
    for _ in range(30):
        qapp.processEvents()
    bar = page.lane_bar
    assert bar.width() <= 916
    for lane, card in bar.cards.items():
        r = card.geometry()
        assert r.right() <= bar.width(), (lane, r)
        for i in range(card.buttons.count()):
            btn = card.buttons.itemAt(i).widget()
            if btn is None or btn.isHidden():
                continue
            top_left = btn.mapTo(card, QtCore.QPoint(0, 0))
            assert top_left.x() >= 0 and top_left.x() + btn.width() <= card.width(), (
                lane, btn.text(), top_left, btn.width(), card.width())
            assert btn.width() >= btn.sizeHint().width(), ("clipped", btn.text())
    out = os.environ.get("HUGMESH_LANE_CARDS_PNG") or str(tmp_path / "lane-cards.png")
    assert host.grab().save(out)
    host.hide()
