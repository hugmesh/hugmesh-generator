"""The lane cards' model (#1571 phase 2): core/mesh_lanes.py and the lane-wide Restart
in core/mesh_controls.py. Qt-free; nothing here runs docker, kubectl or make.

What is pinned:
  * a lane whose state could not be established reads "Not known", never "Stopped",
    and its Restart is refused with the reason (the monitor's I5 rule);
  * a lane's counts are the monitor's own headline rule applied to that lane only
    (finished one-shots and Ingress rows are out of both numbers);
  * a halted kind lane reads "Halted" although it still reports running, and its
    Restart points at Resume; a halt record that could not be read refuses Restart;
  * the devices card is read-only and says where devices start and stop;
  * the compose Restart acts on every row of the compose lane and no kind row, in
    dependency order, skips what a row refuses, keeps going past a failed row, and a
    Cancel stops it between rows.
"""
from __future__ import annotations

import threading

from hugmesh_studio.core import mesh_controls as mc
from hugmesh_studio.core import mesh_lanes as ml
from hugmesh_studio.core import mesh_monitor as mm
from hugmesh_studio.core.qemu_devices import Device


def _unit(name, *, lane="compose", ready=True, state="ok", owner="svc", service="",
          depends_on=(), refusals=(), kind=None, phase="running (healthy)"):
    ctl = mm.UnitControl(kind or ("container" if lane == "compose" else "pod"), name,
                         "hugmesh-local" if lane == "compose" else "ns",
                         tuple(refusals), service=service, depends_on=tuple(depends_on))
    return mm.MeshUnit(lane=lane, namespace="hugmesh-local", name=name, owner=owner,
                       phase=phase if ready else "exited (1)", ready=ready, reason="",
                       state=state, control=ctl)


def _snap(compose=None, kind=None, units=()):
    return mm.MonitorSnapshot(taken_at="10:00:00",
                              compose=compose or mm.LaneState(False, "not started"),
                              kind=kind or mm.LaneState(False, "no kind cluster"),
                              units=tuple(units))


# ── the cards ─────────────────────────────────────────────────────────────────────

def test_no_snapshot_yet_is_not_known_on_both_lanes_never_stopped():
    compose, kind, devices = ml.lane_cards(None, None)
    for card in (compose, kind):
        assert card.status == "Not known" and card.state == "queued"
        assert "not known" in card.restart_refusal
        assert "no snapshot has been taken yet" in card.restart_refusal
    assert devices.status == "Not known"
    assert [c.title for c in (compose, kind, devices)] == [
        "Docker compose", "Kubernetes (kind)", "Emulated devices"]


def test_an_unestablished_lane_says_why_it_is_not_known():
    snap = _snap(compose=mm.LaneState(None, error="docker is not installed"))
    card = ml.compose_card(snap)
    assert card.status == "Not known"
    assert card.detail == "docker is not installed"
    assert "docker is not installed" in card.restart_refusal


def test_a_stopped_lane_has_nothing_to_restart():
    card = ml.compose_card(_snap())
    assert (card.status, card.state, card.running) == ("Stopped", "stopped", False)
    assert card.headline == "Stopped"
    assert "nothing to restart" in card.restart_refusal


def test_counts_are_the_monitors_rule_for_that_lane_only():
    units = [_unit("db"), _unit("api", ready=False, state="failed"),
             _unit("seed", state="completed", ready=False),        # finished one-shot
             _unit("door", owner="Ingress"),                          # an Ingress row
             _unit("pod-a", lane="kind")]                             # other lane
    snap = _snap(compose=mm.LaneState(True, "4 containers"),
                 kind=mm.LaneState(True, "1 pod", halted=False), units=units)
    compose = ml.compose_card(snap)
    assert (compose.ready, compose.total) == (1, 2)
    assert compose.headline == "Running · 1/2 ready"
    assert compose.state == "running", "some ready, some not: amber, not green"
    assert compose.restart_refusal == ""
    kind = ml.kind_card(snap)
    assert (kind.ready, kind.total, kind.state) == (1, 1, "ok")


def test_all_ready_is_green_and_none_ready_is_red():
    up = _snap(compose=mm.LaneState(True, ""), units=[_unit("a"), _unit("b")])
    assert ml.compose_card(up).state == "ok"
    down = _snap(compose=mm.LaneState(True, ""),
                 units=[_unit("a", ready=False, state="failed")])
    assert ml.compose_card(down).state == "failed"


def test_a_halted_kind_lane_reads_halted_and_points_at_resume():
    snap = _snap(kind=mm.LaneState(True, "cluster up", halted=True),
                 units=[_unit("p", lane="kind", ready=False, state="stopped")])
    card = ml.kind_card(snap)
    assert card.status == "Halted" and card.running is True and card.halted is True
    assert "Resume DevOps lane" in card.restart_refusal


def test_an_unreadable_halt_record_refuses_the_halt_and_resume_restart():
    snap = _snap(kind=mm.LaneState(True, "cluster up", halted=None),
                 units=[_unit("p", lane="kind")])
    card = ml.kind_card(snap)
    assert card.status == "Running"
    assert "could not be read" in card.restart_refusal
    ok = ml.kind_card(_snap(kind=mm.LaneState(True, "cluster up", halted=False),
                            units=[_unit("p", lane="kind")]))
    assert ok.restart_refusal == ""


def test_a_running_verb_refuses_restart_on_both_lanes():
    snap = _snap(compose=mm.LaneState(True, ""),
                 kind=mm.LaneState(True, "", halted=False),
                 units=[_unit("a"), _unit("p", lane="kind")])
    compose, kind, _dev = ml.lane_cards(snap, [], busy="Stopping the stack")
    for card in (compose, kind):
        assert "Stopping the stack" in card.restart_refusal


def test_the_devices_card_counts_running_records_and_is_read_only():
    devs = [Device(label="rpi5/pki", state="running"),
            Device(label="x86/worker", state="booting"),
            Device(label="x86/old", state="stopped")]
    card = ml.devices_card(devs)
    assert card.headline == "Running · 1/2 up"
    assert card.state == "running"
    assert "rpi5/pki: running" in card.detail and "x86/old: stopped" in card.detail
    assert card.restart_refusal == ml.DEVICES_NOTE
    empty = ml.devices_card([])
    assert empty.status == "Stopped"
    assert empty.detail == "no emulated device is registered"


# ── the compose lane's Restart all ──────────────────────────────────────────────────

def _lane_units():
    return [
        _unit("hugmesh-local-api-1", service="api", depends_on=("db",)),
        _unit("hugmesh-local-db-1", service="db"),
        _unit("hugmesh-local-seed-1", service="seed", state="completed", ready=False),
        _unit("hugmesh-local-tor-1", service="tor",
              refusals=(("restart", "the tor container carries every domain's onion"),)),
        _unit("argocd-server-1", lane="kind"),
    ]


def test_lane_plan_takes_every_compose_row_in_dependency_order_and_no_kind_row():
    plan = mc.lane_plan(_lane_units(), "compose", "restart")
    assert [u.name for u in plan.targets] == ["hugmesh-local-db-1", "hugmesh-local-api-1"]
    skipped = {u.name: why for u, why in plan.skipped}
    assert "ran to completion" in skipped["hugmesh-local-seed-1"]
    assert "onion" in skipped["hugmesh-local-tor-1"]
    assert "argocd-server-1" not in skipped, "a kind row is not in the compose plan"
    assert plan.summary().startswith("Docker compose — Restart acts on")


def test_the_domain_plan_is_unchanged_by_the_shared_planner():
    rows = [_unit("a", service="a"), _unit("b", service="b")]
    rows = [mm.MeshUnit(**{**r.__dict__, "domain": "acme.example"}) for r in rows]
    plan = mc.domain_plan(rows, "acme.example", "stop")
    assert plan.domain == "acme.example"
    assert [u.name for u in plan.targets] == ["b", "a"]
    assert mc.domain_plan(rows, "other.example", "stop").summary() == (
        "other.example: no row of this mesh serves only this domain.")


def test_run_lane_action_restarts_each_row_says_each_and_keeps_going(monkeypatch):
    ran: list[list[str]] = []

    def fake_run(node, argv, timeout):
        ran.append(argv)
        return (1, "Error: no such container") if "api" in argv[-1] else (0, "")

    monkeypatch.setattr(mc, "_run", fake_run)
    lines: list[str] = []
    ok, text = mc.run_lane_action("/gen", object(), _lane_units(), "compose", "restart",
                                  on_line=lines.append)
    assert ran == [["docker", "restart", "hugmesh-local-db-1"],
                   ["docker", "restart", "hugmesh-local-api-1"]]
    assert ok is False
    assert "1 done, 1 failed (hugmesh-local-api-1)" in text
    assert any("hugmesh-local-seed-1: left alone" in ln for ln in lines)
    assert any("hugmesh-local-api-1: failed (exit 1)" in ln for ln in lines)
    assert any(ln.endswith("hugmesh-local-db-1: done") for ln in lines)


def test_run_lane_action_all_done_is_ok(monkeypatch):
    monkeypatch.setattr(mc, "_run", lambda node, argv, timeout: (0, ""))
    ok, text = mc.run_lane_action("/gen", object(), _lane_units(), "compose", "restart")
    assert ok is True and text.startswith("Restart Docker compose: 2 done")


def test_cancel_stops_between_rows_and_says_how_many_were_left(monkeypatch):
    cancel = threading.Event()

    def fake_run(node, argv, timeout):
        cancel.set()                      # pressed while the first row restarts
        return 0, ""

    monkeypatch.setattr(mc, "_run", fake_run)
    ok, text = mc.run_lane_action("/gen", object(), _lane_units(), "compose", "restart",
                                  cancel=cancel)
    assert ok is False
    assert "cancelled — 1 done, 1 left as they were" in text


def test_nothing_to_restart_runs_nothing(monkeypatch):
    monkeypatch.setattr(mc, "_run", lambda *a: (_ for _ in ()).throw(AssertionError))
    ok, text = mc.run_lane_action("/gen", object(), [], "compose", "restart")
    assert ok is False and "no row of this lane is running" in text
