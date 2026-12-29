"""RESTART a mesh made before (the operator, 2026-12-28): the core half, Qt-free.

"there's no quick way to restart a prior created mesh and that should be with the
local mesh options of join and generate in the studio and despite this it's been
unable to restart the prior local mesh"

Pinned here:

* ``restore_plan`` marks the one BLOCKED case a restart may act on (``running``), and
  ``can_restart`` refuses the others: a missing credential copy, and docker not
  answering (UNKNOWN is never a yes);
* ``LocalMeshBootstrap.restart_saved`` stops a running copy FIRST (``stack.stop()``,
  which is ``make stack-halt``: data kept; never the tailnet overlay, which neither
  start path brings back), re-reads the plan, then runs the warm start or the
  restore; a failed stop, or containers still up after it, start nothing;
* ``mesh-restart ID`` on the CLI is the same verb;
* ``restart_sentence`` / ``restart_refusal``, the words both faces show.

No docker is run: the plan is fed in, and the stack node is a stand-in.
"""
from __future__ import annotations

from types import SimpleNamespace

import pytest

from hugmesh_studio.core import local_mesh_bootstrap as lmb
from hugmesh_studio.core import saved_meshes as sm


@pytest.fixture(autouse=True)
def _isolated_state_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    # pin a Linux host: teardown_refusal is the native-Windows gate
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "teardown_refusal",
                        staticmethod(lambda osname=None: ""))


def _rec(n=3, copied=False):
    rec = sm.SavedMesh(id="20261228-000000-abcdef", label="earlier mesh")
    rec.volumes = {"inventory": [{"name": f"hugmesh-local_v{i}"} for i in range(n)]}
    if copied:
        rec.credentials = {"e2e_file": {"copied": True, "path": "/nope",
                                        "copy": "e2e-credentials"}}
    return rec


# ── 1. the plan ──────────────────────────────────────────────────────────────────
def test_a_running_mesh_is_blocked_for_start_but_restartable():
    plan = sm.restore_plan(_rec(), volumes_present=True, images_present=True,
                           mesh_running=True)
    assert plan.mode == sm.MODE_BLOCKED
    assert plan.running is True
    assert plan.can_start() is False and plan.can_restart() is True


def test_a_missing_credential_copy_is_never_restartable_even_when_running():
    plan = sm.restore_plan(_rec(), volumes_present=True, images_present=True,
                           mesh_running=True, copies_missing=("/gone/secrets.json",))
    assert plan.mode == sm.MODE_BLOCKED
    assert plan.running is False
    assert plan.can_restart() is False


@pytest.mark.parametrize("facts", [
    dict(volumes_present=None, images_present=True, mesh_running=False),
    dict(volumes_present=True, images_present=None, mesh_running=False),
    dict(volumes_present=True, images_present=True, mesh_running=None),
    dict(volumes_present=True, images_present=True, mesh_running=False,
         unanswered=("volumes",)),
])
def test_docker_not_answering_is_never_a_restart(facts):
    plan = sm.restore_plan(_rec(), **facts)
    assert plan.mode == sm.MODE_UNKNOWN
    assert plan.can_restart() is False


def test_stopped_with_data_and_data_gone_are_both_restartable():
    warm = sm.restore_plan(_rec(), volumes_present=True, images_present=True)
    cold = sm.restore_plan(_rec(), volumes_present=False, images_present=True,
                           volumes_missing=tuple(f"hugmesh-local_v{i}" for i in range(3)))
    assert warm.mode == sm.MODE_START and warm.can_restart()
    assert cold.mode == sm.MODE_RESEED and cold.can_restart()


# ── 2. the words ─────────────────────────────────────────────────────────────────
def test_restart_sentence_says_what_the_button_does():
    running = sm.RestorePlan(sm.MODE_BLOCKED, "Blocked — …", running=True)
    assert "stops it" in sm.restart_sentence(running)
    assert "data kept" in sm.restart_sentence(running)
    warm = sm.RestorePlan(sm.MODE_START, "Start: …")
    assert "reattaches its data" in sm.restart_sentence(warm)
    assert "cold build" not in sm.restart_sentence(warm)
    cold_build = sm.RestorePlan(sm.MODE_START, "Start (cold build): …",
                                warnings=("the service images are gone — the start is "
                                          "a COLD build (hours)",))
    assert "cold build" in sm.restart_sentence(cold_build)
    reseed = sm.RestorePlan(sm.MODE_RESEED, "Restore (reseed): …")
    assert "seeds it again" in sm.restart_sentence(reseed)
    unknown = sm.RestorePlan(sm.MODE_UNKNOWN, "Docker did not answer …")
    assert sm.restart_sentence(unknown) == "Docker did not answer …"


def test_restart_refusal():
    ok = sm.RestorePlan(sm.MODE_START, "Start: …")
    assert sm.restart_refusal(ok) == ""
    assert sm.restart_refusal(ok, running_verb="Bootstrapping").startswith(
        "Still running: Bootstrapping")
    blocked = sm.RestorePlan(sm.MODE_BLOCKED, "Blocked — copies missing.")
    assert sm.restart_refusal(blocked) == "Blocked — copies missing."


# ── 3. restart_saved ─────────────────────────────────────────────────────────────
class _Stack:
    def __init__(self, stop_ok=True):
        self.calls = []
        self.stop_ok = stop_ok

    def stop(self):
        self.calls.append("stop")
        return self.stop_ok, "halted"


def _boot(monkeypatch, plans, stack):
    """A bootstrap whose live plans come from ``plans`` in order, whose stack node
    is ``stack``, and whose two start paths only record that they ran."""
    boot = lmb.LocalMeshBootstrap(".", lmb.LocalMeshBootstrapConfig())
    seq = list(plans)
    ran = []

    def live(rec, note):
        plan = seq.pop(0)
        if plan is None:
            note("[saved-mesh] refused — could not be established")
        return plan
    monkeypatch.setattr(boot, "_live_plan", live)
    monkeypatch.setattr(boot, "_stack_node", lambda: stack)
    monkeypatch.setattr(boot, "_overlay_stop",
                        lambda: ran.append("overlay-stop") or (True, ""))
    monkeypatch.setattr(boot, "start_saved",
                        lambda rec, on_line=None, cancel=None:
                        ran.append("start_saved") or (True, ["[done] warm"]))
    monkeypatch.setattr(boot, "restore",
                        lambda rec, on_line=None, cancel=None:
                        ran.append("restore") or (True, ["[done] reseeded"]))
    return boot, ran


RUNNING = sm.RestorePlan(sm.MODE_BLOCKED, "Blocked — a local mesh is running.",
                         running=True)
WARM = sm.RestorePlan(sm.MODE_START, "Start: reattaches 3 data volume(s).")
COLD = sm.RestorePlan(sm.MODE_RESEED, "Restore (reseed): the data volumes are gone.")


def test_a_running_mesh_is_halted_then_started_warm(monkeypatch):
    stack = _Stack()
    boot, ran = _boot(monkeypatch, [RUNNING, WARM], stack)
    lines = []
    ok, log = boot.restart_saved(_rec(), on_line=lines.append)
    assert ok is True
    assert stack.calls == ["stop"]
    assert ran == ["start_saved"]            # never the overlay stop, never a restore
    assert any("stopping it first" in ln and "data volume is kept" in ln
               for ln in lines)
    assert "[done] warm" in log


def test_a_stopped_mesh_starts_without_a_stop(monkeypatch):
    stack = _Stack()
    boot, ran = _boot(monkeypatch, [WARM], stack)
    ok, _log = boot.restart_saved(_rec())
    assert ok is True and stack.calls == [] and ran == ["start_saved"]


def test_data_gone_after_the_stop_restores(monkeypatch):
    stack = _Stack()
    boot, ran = _boot(monkeypatch, [RUNNING, COLD], stack)
    ok, _log = boot.restart_saved(_rec())
    assert ok is True and stack.calls == ["stop"] and ran == ["restore"]


def test_a_failed_stop_starts_nothing(monkeypatch):
    stack = _Stack(stop_ok=False)
    boot, ran = _boot(monkeypatch, [RUNNING, WARM], stack)
    ok, log = boot.restart_saved(_rec())
    assert ok is False and ran == []
    assert any("could not be stopped" in ln for ln in log)


def test_still_running_after_the_stop_starts_nothing(monkeypatch):
    stack = _Stack()
    boot, ran = _boot(monkeypatch, [RUNNING, RUNNING], stack)
    ok, log = boot.restart_saved(_rec())
    assert ok is False and ran == []
    assert any("still up after the stop" in ln for ln in log)


@pytest.mark.parametrize("plan", [
    None,                                                    # not established
    sm.RestorePlan(sm.MODE_UNKNOWN, "Docker did not answer (volumes)."),
    sm.RestorePlan(sm.MODE_BLOCKED, "Blocked — credential copies missing."),
])
def test_what_cannot_be_restarted_stops_nothing(monkeypatch, plan):
    stack = _Stack()
    boot, ran = _boot(monkeypatch, [plan], stack)
    ok, _log = boot.restart_saved(_rec())
    assert ok is False and stack.calls == [] and ran == []


def test_a_record_whose_lane_is_gone_is_refused_first(monkeypatch):
    stack = _Stack()
    boot, ran = _boot(monkeypatch, [RUNNING, WARM], stack)
    boot.lane_refusal = "its worktree is gone"
    ok, log = boot.restart_saved(_rec())
    assert ok is False and stack.calls == [] and ran == []
    assert log == ["[restart] refused — its worktree is gone"]


def test_cancel_before_the_stop_stops_nothing(monkeypatch):
    stack = _Stack()
    boot, ran = _boot(monkeypatch, [RUNNING, WARM], stack)
    cancel = SimpleNamespace(is_set=lambda: True)
    ok, _log = boot.restart_saved(_rec(), cancel=cancel)
    assert ok is False and stack.calls == [] and ran == []


# ── 4. the CLI ───────────────────────────────────────────────────────────────────
def test_cli_mesh_restart_runs_restart_saved(monkeypatch, capsys):
    rec = _rec()
    sm.save(rec)
    seen = []
    monkeypatch.setattr(sm, "probe_state", lambda r: dict(
        volumes_present=True, images_present=True, mesh_running=True))
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "restart_saved",
                        lambda self, r, on_line=None, cancel=None:
                        seen.append(r.id) or (True, []))
    rc = lmb.main(["mesh-restart", rec.id])
    assert rc == 0 and seen == [rec.id]
    assert "stopped first" in capsys.readouterr().out


def test_cli_mesh_restart_refuses_what_cannot_restart(monkeypatch):
    rec = _rec()
    sm.save(rec)
    seen = []
    monkeypatch.setattr(sm, "probe_state", lambda r: dict(
        volumes_present=True, images_present=True, mesh_running=None))
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "restart_saved",
                        lambda self, r, on_line=None, cancel=None:
                        seen.append(r.id) or (True, []))
    assert lmb.main(["mesh-restart", rec.id]) == 1
    assert seen == []
