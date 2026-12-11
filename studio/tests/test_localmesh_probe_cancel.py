"""A status check that Docker never answers can be stopped from the GUI (#602).

WHY THIS TEST EXISTS. The local-mesh page's status probes are chains of blocking
``subprocess.run(..., timeout=30)`` docker calls. #267's fix (PR #291) lets those probe
threads FINISH instead of killing them, because a QThread killed mid-call takes the
Studio down; that left a hung daemon holding each probe for its whole timeout (about
95 s for the e2e gate) with nothing the operator could do.

#602 asks for the other half: stop the SUBPROCESS, never the thread. These tests hang a
fake ``docker`` on PATH (it starts a child of its own and waits, the way a stuck
``docker compose ps`` does), then check that:

* ``core.probe_cancel`` kills the call and its whole process group within moments, and
  the core status methods fold that into an ordinary answer;
* outside a cancel scope ``probe_cancel.run`` is plain ``subprocess.run``, so every other
  caller is unchanged;
* the GUI probes emit ``cancelled`` instead of a false "stopped"; and
* the page offers "Stop checking" once a check is out too long, and pressing it ends every
  check it has in flight, leaving the mesh's state as unknown.
"""
from __future__ import annotations

import os
import stat
import subprocess
import sys
import threading
import time

import pytest

from hugmesh_studio.core import probe_cancel
from hugmesh_studio.core.local_stack_node import LocalStackNode
from hugmesh_studio.core.mesh_node import MeshNode

pytestmark = pytest.mark.skipif(sys.platform == "win32",
                                reason="the fake docker is a POSIX shell script")

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)

#: How quickly a stopped check must let its thread go. The fake call waits 60 s, so
#: anything under this is the cancel working rather than the call ending by itself.
_CANCEL_BUDGET_S = 3.0

_FAKE_DOCKER = """#!/bin/sh
# `docker compose version` answers at once, so _compose_base() picks compose v2.
case "$*" in
  *"compose version"*) echo "Docker Compose version v2.99.0"; exit 0 ;;
esac
# Anything else hangs, the way a stuck daemon does, with a child of its own.
sleep 60 &
echo $! >> "@PIDS@"
wait
"""


@pytest.fixture
def hung_docker(tmp_path, monkeypatch):
    """Put a ``docker`` on PATH that hangs on every call but ``compose version``.
    Yields the file the hung calls write their child pids to."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    pids = tmp_path / "hung.pids"
    pids.write_text("")
    docker = bindir / "docker"
    # The pid file is written INTO the script: the core methods run docker with an env
    # of their own, so a variable set here would not reach it.
    docker.write_text(_FAKE_DOCKER.replace("@PIDS@", str(pids)))
    docker.chmod(docker.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    monkeypatch.setenv("PATH", f"{bindir}{os.pathsep}{os.environ.get('PATH', '')}")
    yield pids
    # Never leave a fake call behind, whatever a failing test did.
    for line in pids.read_text().split():
        try:
            os.kill(int(line), 9)
        except (ProcessLookupError, ValueError):
            pass


def _gone(pid: int) -> bool:
    """True once ``pid`` no longer runs (a zombie waiting for init counts as gone)."""
    try:
        with open(f"/proc/{pid}/stat") as f:
            return f.read().split(")")[-1].split()[0] == "Z"
    except FileNotFoundError:
        return True
    except OSError:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        return False


def _wait_for_hang(pids_file, n=1, timeout_s=5.0):
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        got = [int(x) for x in pids_file.read_text().split()]
        if len(got) >= n:
            return got
        time.sleep(0.02)
    raise AssertionError("the fake docker call never started")


def _stopped_in_background(call, token):
    """Run ``call`` on a thread inside ``token``'s scope; return (thread, box)."""
    box = {}

    def body():
        with probe_cancel.scope(token):
            try:
                box["value"] = call()
            except BaseException as e:        # noqa: BLE001 — the test inspects it
                box["error"] = e
    t = threading.Thread(target=body, daemon=True)
    t.start()
    return t, box


# ── core: probe_cancel itself ───────────────────────────────────────────────────

def test_cancel_kills_a_hung_call_and_its_children(hung_docker):
    token = probe_cancel.CancelToken()
    t, box = _stopped_in_background(
        lambda: probe_cancel.run(["docker", "compose", "ps", "-q"], timeout=30,
                                 capture_output=True, text=True), token)
    [child] = _wait_for_hang(hung_docker)
    t0 = time.monotonic()
    token.cancel()
    t.join(_CANCEL_BUDGET_S)
    assert not t.is_alive(), "the call was not stopped; the probe is still waiting"
    assert time.monotonic() - t0 < _CANCEL_BUDGET_S
    assert isinstance(box.get("error"), probe_cancel.ProbeCancelled), box
    # a ProbeCancelled IS a SubprocessError, which is what every probe already catches
    assert isinstance(box["error"], subprocess.SubprocessError)
    deadline = time.monotonic() + 2
    while not _gone(child) and time.monotonic() < deadline:
        time.sleep(0.02)
    assert _gone(child), "the hung call's own child survived the cancel"


def test_a_cancelled_token_starts_nothing(tmp_path):
    token = probe_cancel.CancelToken()
    token.cancel()
    marker = tmp_path / "ran"
    with probe_cancel.scope(token):
        with pytest.raises(probe_cancel.ProbeCancelled):
            probe_cancel.run(["sh", "-c", f"touch {marker}"], timeout=5)
    assert not marker.exists()


def test_inside_a_scope_it_still_behaves_like_subprocess_run():
    with probe_cancel.scope(probe_cancel.CancelToken()):
        r = probe_cancel.run(["sh", "-c", "echo hi; echo err >&2; exit 3"],
                             capture_output=True, text=True, timeout=5)
        assert (r.returncode, r.stdout, r.stderr) == (3, "hi\n", "err\n")
        with pytest.raises(subprocess.CalledProcessError) as e:
            probe_cancel.run(["sh", "-c", "exit 4"], check=True, timeout=5)
        assert e.value.returncode == 4
        r = probe_cancel.run(["cat"], input="fed", capture_output=True, text=True,
                             timeout=5)
        assert r.stdout == "fed"
        # A plain timeout is still a TIMEOUT, not a cancel, and it is still prompt.
        t0 = time.monotonic()
        with pytest.raises(subprocess.TimeoutExpired) as e:
            probe_cancel.run(["sleep", "30"], timeout=0.3)
        assert not isinstance(e.value, probe_cancel.ProbeCancelled)
        assert time.monotonic() - t0 < _CANCEL_BUDGET_S


def test_outside_a_scope_it_is_subprocess_run(monkeypatch):
    """No token in scope: the very same call reaches subprocess.run, so every other
    caller of the core methods (and every test that fakes subprocess.run) is unchanged."""
    seen = {}

    def fake_run(args, **kw):
        seen["args"], seen["kw"] = args, kw
        return "the result"

    monkeypatch.setattr(subprocess, "run", fake_run)
    assert probe_cancel.current() is None
    got = probe_cancel.run(["docker", "ps"], timeout=7, capture_output=True,
                           cwd="/x", text=True)
    assert got == "the result"
    assert seen["args"] == ["docker", "ps"]
    assert seen["kw"] == dict(timeout=7, check=False, capture_output=True, input=None,
                              cwd="/x", text=True)


def test_a_scope_belongs_to_its_own_thread():
    token = probe_cancel.CancelToken()
    other = {}
    with probe_cancel.scope(token):
        assert probe_cancel.current() is token
        t = threading.Thread(target=lambda: other.setdefault("tok", probe_cancel.current()))
        t.start()
        t.join()
    assert other["tok"] is None
    assert probe_cancel.current() is None


# ── core: the status methods the GUI probes call ────────────────────────────────

@pytest.mark.real_stack_probes          # the REAL status(), on the fake docker
def test_local_stack_status_answers_promptly_when_stopped(hung_docker):
    node = LocalStackNode(GENERATOR_DIR)
    if not os.path.exists(node.compose_file):
        pytest.skip("no compose file in this checkout")
    token = probe_cancel.CancelToken()
    t, box = _stopped_in_background(node.status, token)
    _wait_for_hang(hung_docker)
    token.cancel()
    t.join(_CANCEL_BUDGET_S)
    assert not t.is_alive()
    st = box["value"]
    assert st.running is False and "cancelled" in st.detail


@pytest.mark.real_stack_probes          # the REAL status(), on the fake docker
def test_mesh_node_status_answers_promptly_when_stopped(hung_docker, tmp_path):
    wd = tmp_path / "wd"
    wd.mkdir()
    (wd / "docker-compose.mesh.yml").write_text("services: {}\n")
    node = MeshNode(GENERATOR_DIR, workdir=str(wd))
    token = probe_cancel.CancelToken()
    t, box = _stopped_in_background(node.status, token)
    _wait_for_hang(hung_docker)
    token.cancel()
    t.join(_CANCEL_BUDGET_S)
    assert not t.is_alive()
    assert box["value"].running is False


# ── GUI: the probes and the page ────────────────────────────────────────────────

@pytest.fixture(scope="module")
def qapp():
    # The importorskip lives HERE, not at module level: the Qt-free tests above must
    # still run in the pre-merge job that installs no binding (#537's guard).
    qt = pytest.importorskip("hugmesh_studio.gui.qt",
                             reason="no Qt binding (PySide6/PyQt6) installed")
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    QtWidgets = qt.QtWidgets
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-tests"]))


class _HungNode:
    """Probe target whose every status question goes to the (hung) docker on PATH."""
    web_url = "http://localhost:8088"

    @staticmethod
    def _ask():
        probe_cancel.run(["docker", "compose", "ps", "-q"], timeout=30,
                         capture_output=True, text=True)

    def status(self):
        try:
            self._ask()
        except (OSError, subprocess.SubprocessError) as e:
            return MeshStatusLike(False, str(e))
        return MeshStatusLike(True, "1 container(s)")

    def e2e_ready(self, environment="docker"):
        try:
            self._ask()
        except (OSError, subprocess.SubprocessError) as e:
            return [str(e)]
        return []


class MeshStatusLike:
    def __init__(self, running, detail):
        self.running, self.detail = running, detail


def _pump(qapp, until, timeout_s):
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        qapp.processEvents()
        if until():
            return True
        time.sleep(0.01)
    qapp.processEvents()
    return until()


@pytest.mark.parametrize("kind", ["status", "e2e"])
def test_a_gui_probe_stops_and_says_cancelled_not_stopped(qapp, hung_docker, kind):
    from hugmesh_studio.gui.pages import localmesh as lm
    from hugmesh_studio.gui.pages._widgets import own_probe

    holder = type("Holder", (), {})()
    probe = (lm._StatusProbe(_HungNode()) if kind == "status"
             else lm._E2EGateProbe(_HungNode()))
    own_probe(holder, "probe", probe)
    got = {"result": [], "cancelled": 0}
    probe.result.connect(lambda *a: got["result"].append(a))
    probe.cancelled.connect(lambda: got.__setitem__("cancelled", got["cancelled"] + 1))
    probe.start()
    _wait_for_hang(hung_docker)
    t0 = time.monotonic()
    probe.cancel()
    assert probe.wait(int(_CANCEL_BUDGET_S * 1000)), "the probe thread did not finish"
    assert time.monotonic() - t0 < _CANCEL_BUDGET_S
    assert _pump(qapp, lambda: got["cancelled"] == 1, 2.0)
    assert got["result"] == [], "a stopped check must not be reported as an answer"


@pytest.fixture
def page(qapp, monkeypatch, hung_docker):
    """A LocalMeshPage whose docker status checks all hang on the fake docker."""
    from types import SimpleNamespace

    from hugmesh_studio.core import local_mesh_bootstrap as lmb
    from hugmesh_studio.core import saved_meshes
    from hugmesh_studio.gui.pages import localmesh as lm

    node = _HungNode()
    monkeypatch.setattr(MeshNode, "status", lambda self: node.status())
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "_stack_node", lambda self: node)
    monkeypatch.setattr(saved_meshes, "probe_state",
                        lambda rec, project="": {"volumes_present": False,
                                                 "images_present": False})
    monkeypatch.setattr(lm.LocalMeshPage, "PROBE_HANG_MS", 150)
    p = lm.LocalMeshPage(SimpleNamespace(generator_dir=GENERATOR_DIR, cfg=SimpleNamespace(),
                                         localmesh_selected=True))
    yield p
    p.cancel_probes()
    for name in ("_probe", "_node_probe", "_e2e_probe", "_e2e_cat_probe", "_creds_probe",
                 "_saved_probe", "_monitor_probe", "_scale_worker"):
        t = getattr(p, name, None)
        if t is not None:
            t.wait(5000)
    qapp.processEvents()
    p.deleteLater()


def test_the_page_offers_stop_checking_and_it_ends_every_check(qapp, page, hung_docker):
    page.initializePage()
    assert page.probe_stop_btn.isHidden(), "offered before any check had time to answer"
    assert page._node_probe.isRunning() and page._probe.isRunning() \
        and page._e2e_probe.isRunning()
    _wait_for_hang(hung_docker, n=3)

    assert _pump(qapp, lambda: not page.probe_stop_btn.isHidden(), 3.0), \
        "a check stuck past PROBE_HANG_MS was never offered a stop"

    t0 = time.monotonic()
    page.probe_stop_btn.click()
    for name in ("_node_probe", "_probe", "_e2e_probe"):
        t = getattr(page, name, None)
        if t is not None:
            assert t.wait(int(_CANCEL_BUDGET_S * 1000)), f"{name} kept waiting on docker"
    assert time.monotonic() - t0 < _CANCEL_BUDGET_S
    _pump(qapp, lambda: page._node_probe is None and page._probe is None
          and page._e2e_probe is None, 2.0)

    # Unknown stays unknown: nothing was established about the mesh.
    assert page._mesh_up is None
    assert "not known" in page._mesh_state_label.text()
    status = page.status.text()
    assert "not known" in status and "Status: stopped" not in status
    assert not page.e2e_btn.isEnabled()
    assert "stopped before Docker answered" in page.e2e_btn.toolTip()
    assert page.probe_stop_btn.isHidden()


class _QuickNode(_HungNode):
    _ask = staticmethod(lambda: None)


def test_the_join_node_check_alone_is_enough_to_offer_a_stop(qapp, monkeypatch, page,
                                                             hung_docker):
    """Only the node's own status check hangs; the stack's checks answer at once."""
    from hugmesh_studio.core import local_mesh_bootstrap as lmb
    quick = _QuickNode()
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "_stack_node", lambda self: quick)
    page.initializePage()
    _wait_for_hang(hung_docker, n=1)
    assert _pump(qapp, lambda: not page.probe_stop_btn.isHidden(), 3.0)
    page.probe_stop_btn.click()
    assert page._node_probe is None or page._node_probe.wait(int(_CANCEL_BUDGET_S * 1000))
    _pump(qapp, lambda: page._node_probe is None, 2.0)
    assert "not known" in page.status.text()


def test_the_offer_goes_away_when_docker_answers_late(qapp, monkeypatch, page,
                                                     hung_docker):
    """A slow daemon that DOES answer takes the offer back down by itself."""
    from hugmesh_studio.core import local_mesh_bootstrap as lmb
    quick = _QuickNode()
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "_stack_node", lambda self: quick)
    page.initializePage()
    [child] = _wait_for_hang(hung_docker, n=1)
    assert _pump(qapp, lambda: not page.probe_stop_btn.isHidden(), 3.0)
    os.kill(child, 9)                          # the fake call now returns on its own
    assert _pump(qapp, lambda: page._node_probe is None, 5.0)
    _pump(qapp, lambda: page.probe_stop_btn.isHidden(), 1.0)
    assert page.probe_stop_btn.isHidden(), "the offer outlived every check"
    assert "Status: running" in page.status.text()


def test_a_quick_answer_never_shows_the_offer(qapp, monkeypatch, page, hung_docker):
    """Docker answering in time must not flash "Stop checking" at the operator."""
    monkeypatch.setattr(_HungNode, "_ask", staticmethod(lambda: None))
    page.initializePage()
    _pump(qapp, lambda: page._node_probe is None and page._probe is None
          and page._e2e_probe is None, 3.0)
    _pump(qapp, lambda: False, 0.4)            # past PROBE_HANG_MS
    assert page.probe_stop_btn.isHidden()
    assert "Status: stopped" in page.status.text() \
        or "Status: running" in page.status.text()


def test_quitting_stops_the_checks_too(qapp, hung_docker):
    """cancel_in_flight_probes (wired to aboutToQuit) reaches every cancellable probe."""
    from hugmesh_studio.gui.pages import localmesh as lm
    from hugmesh_studio.gui.pages import _widgets

    holder = type("Holder", (), {})()
    probe = _widgets.own_probe(holder, "probe", lm._StatusProbe(_HungNode()))
    probe.start()
    _wait_for_hang(hung_docker)
    assert _widgets.cancel_in_flight_probes() >= 1
    assert probe.wait(int(_CANCEL_BUDGET_S * 1000))
    qapp.processEvents()
