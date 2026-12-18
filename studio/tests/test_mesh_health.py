"""Mesh health watch (core/mesh_health.py + the tray's notification hook): a person running the mesh
is TOLD when memory runs low or a mesh service is stopped by the system, goes unhealthy or restarts.

Inputs are injected (docker rows, meminfo, clock): no daemon, no /proc dependence."""
import os

import pytest

from hugmesh_studio.core import mesh_health as mh
from hugmesh_studio.core.host_resources import GIB

P = "hugmesh-local"


def _mem(avail_gib=16.0, swap_total_gib=4.0, swap_free_gib=4.0):
    return {"MemAvailable": int(avail_gib * GIB), "SwapTotal": int(swap_total_gib * GIB),
            "SwapFree": int(swap_free_gib * GIB)}


class Docker:
    def __init__(self, rows):
        self.rows = rows

    def __call__(self, project):
        return self.rows


def _mon(rows=(), mem=None, clock=None, cooldown=1800):
    d = Docker(list(rows))
    m = mh.MeshHealthMonitor([P], runner=d, meminfo=lambda: mem if mem is not None else _mem(),
                             cooldown_s=cooldown, clock=clock or (lambda: 0.0))
    return m, d


def test_a_healthy_mesh_says_nothing():
    m, _ = _mon([(f"{P}-cassandra-1", "Up 3 hours (healthy)"),
                 (f"{P}-cassandra-init-1", "Exited (0) 3 hours ago")])
    assert m.poll() == []


def test_sigterm_exit_is_reported_as_the_low_memory_killer_and_only_once():
    m, d = _mon([(f"{P}-cassandra-1", "Exited (143) 2 minutes ago")])
    ev = m.poll()
    assert [e.key for e in ev] == [f"stopped:{P}-cassandra-1"]
    assert ev[0].severity == mh.CRITICAL
    assert "SIGTERM" in ev[0].message and "cassandra" in ev[0].title
    assert m.poll() == []                       # same state: not announced again
    d.rows = [(f"{P}-cassandra-1", "Up 5 seconds (health: starting)")]
    assert m.poll() == []                       # recovered quietly
    d.rows = [(f"{P}-cassandra-1", "Exited (137) 1 second ago")]
    assert [e.key for e in m.poll()] == [f"stopped:{P}-cassandra-1"]   # a NEW occurrence speaks again


def test_unhealthy_and_restarting_are_reported():
    m, _ = _mon([(f"{P}-games-bff-1", "Up 15 minutes (unhealthy)"),
                 (f"{P}-x-1", "Restarting (1) 5 seconds ago")])
    keys = sorted(e.key for e in m.poll())
    assert keys == [f"restarting:{P}-x-1", f"unhealthy:{P}-games-bff-1"]


def test_low_memory_warns_then_waits_out_the_cooldown():
    now = [0.0]
    m, _ = _mon(mem=_mem(avail_gib=3.0), clock=lambda: now[0], cooldown=1800)
    first = m.poll()
    assert [e.key for e in first] == ["memory"] and first[0].severity == mh.WARNING
    now[0] = 600
    assert m.poll() == []
    now[0] = 1900
    assert [e.key for e in m.poll()] == ["memory"]


def test_very_low_memory_or_full_swap_is_critical_or_warned():
    m, _ = _mon(mem=_mem(avail_gib=1.0))
    assert m.poll()[0].severity == mh.CRITICAL
    m2, _ = _mon(mem=_mem(avail_gib=16.0, swap_total_gib=4.0, swap_free_gib=0.1))
    assert [e.key for e in m2.poll()] == ["memory"]


def test_unreadable_memory_and_unreadable_docker_never_raise_or_alarm():
    m = mh.MeshHealthMonitor([P], runner=lambda p: None, meminfo=lambda: {})
    assert m.poll() == []                       # docker never answered: unknown, not an alarm


def test_docker_going_away_after_answering_is_reported_once():
    d = Docker([(f"{P}-a-1", "Up 1 hour (healthy)")])
    m = mh.MeshHealthMonitor([P], runner=d, meminfo=lambda: _mem())
    assert m.poll() == []
    d.rows = None
    assert [e.key for e in m.poll()] == ["docker-down"]
    assert m.poll() == []


def test_a_whole_mesh_outage_collapses_to_one_notification():
    rows = [(f"{P}-svc{i}-1", "Exited (143) 1 minute ago") for i in range(12)]
    m, _ = _mon(rows)
    out = mh.summarize(m.poll())
    assert len(out) == 1 and out[0].key == "many" and "12 mesh services" in out[0].title


def test_a_raising_runner_is_swallowed():
    def boom(project):
        raise RuntimeError("nope")
    assert mh.MeshHealthMonitor([P], runner=boom, meminfo=lambda: _mem()).poll() == []


def test_classify_texts():
    assert mh.classify("Exited (0) 2 hours ago") == "ok"
    assert mh.classify("Exited (1) 2 hours ago") == "stopped:1"
    assert mh.classify("Up 2 hours (healthy)") == "ok"
    assert mh.classify("Up 2 minutes (unhealthy)") == "unhealthy"
    assert mh.classify("Restarting (2) 3 seconds ago") == "restarting"


# ---- the tray shows them -------------------------------------------------------------------
os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
try:                                  # guarded, NOT a module-level importorskip: that would skip
    from hugmesh_studio.gui import tray as tray_mod          # the Qt-free tests above in a job
    from hugmesh_studio.gui.qt import QtWidgets              # with no Qt binding (#537)
    HAVE_QT = True
except Exception:                     # no PySide6/PyQt6 here
    tray_mod = QtWidgets = None
    HAVE_QT = False

GENERATOR_DIR = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


@pytest.mark.skipif(not HAVE_QT, reason="no Qt binding installed")
def test_the_tray_shows_a_desktop_notification_for_each_event(monkeypatch, tmp_path):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication(["t"])
    shown = []
    mon = mh.MeshHealthMonitor([], runner=lambda p: [], meminfo=lambda: _mem())
    t = tray_mod.build_tray(GENERATOR_DIR, show_mesh=False, show_stack=True)
    t.showMessage = lambda title, msg, icon, ms: shown.append((title, msg, icon, ms))
    t.show_health_events([mh.HealthEvent("k", mh.CRITICAL, "cassandra was stopped by the system", "m")])
    assert shown and shown[0][0] == "cassandra was stopped by the system"
    assert shown[0][2] == QtWidgets.QSystemTrayIcon.MessageIcon.Critical
    del mon, app


# ---- protection: the services whose loss takes the mesh down are shielded from the low-memory killer ----
def _oom_adj(compose_text: str, service: str):
    """oom_score_adj of a top-level compose service, read from the text (no YAML dependency)."""
    import re
    m = re.search(rf"^  {re.escape(service)}:\n(.*?)(?=^  \S|^\S|\Z)", compose_text, re.S | re.M)
    assert m, f"service {service} not found"
    a = re.search(r"^    oom_score_adj:\s*(-?\d+)", m.group(1), re.M)
    return int(a.group(1)) if a else None


def test_the_front_door_and_the_identity_store_are_shielded_from_the_low_memory_killer():
    stack = os.path.join(GENERATOR_DIR, "tests", "stack")
    want = {"compose.local.yaml": ("hugmesh-fe-gateway", "hugmesh-be-gateway"),
            "compose.real.yaml": ("casdoor-db",)}
    for fname, names in want.items():
        with open(os.path.join(stack, fname), encoding="utf-8") as fh:
            text = fh.read()
        for n in names:
            adj = _oom_adj(text, n)
            assert adj is not None and adj <= -500, f"{fname}:{n} must set oom_score_adj <= -500"
