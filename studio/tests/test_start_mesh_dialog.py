"""Start a mesh… (operator ask 2026-12-14): which mesh runs, which one starts, and
what it brings up, confirmed before anything starts.

"Make sure that the start buttons at the bottom are redone to make it clear which mesh
is running and select which one and confirm before starting including a prompt showing
which domains are starting (internal and external) and if it is and should try to
follow its golive plan. The selected options preselected for that mesh's services
available should be selected as saved but unselectable with an indicator saying this
was changed."

core/start_plan.py says what a start brings up; gui/pages/_start_mesh_dialog.py shows
it; the local-mesh page asks before every start and goes live after it when asked.
"""
from __future__ import annotations

import os
import types

import pytest

from hugmesh_studio.core import docker_golive as dg
from hugmesh_studio.core import start_plan as sp
from hugmesh_studio.core.local_mesh_bootstrap import LocalMeshBootstrapConfig

pytestmark = pytest.mark.real_start_dialog


def _cfg(env="prod", apex="shop.example.org", rows=(), tor=False) -> dict:
    return LocalMeshBootstrapConfig(env=env, cluster_domain=apex, with_tor=tor,
                                    domains=tuple(rows)).to_dict()


ROWS = ({"name": "shop.example.org", "optional_services": ["chat"]},
        {"name": "blog.example.org", "optional_services": ["wiki", "chat"]},
        {"name": "dev.shop.test", "optional_services": []})


# ── the plan (Qt-free) ─────────────────────────────────────────────────────────────

def test_internal_and_external_names_are_told_apart():
    p = sp.plan_for(_cfg(rows=ROWS, tor=True), label="Shop", https_port=8490)
    assert p.prod and p.tor
    assert p.front_door == "https://localhost:8490"
    assert p.external == ("shop.example.org", "blog.example.org")
    assert p.internal == ("dev.shop.test",), "a .test name is never public"
    blog = next(d for d in p.domains if d.name == "blog.example.org")
    assert blog.services == ("wiki", "chat") and blog.changed == ""


def test_a_test_mesh_has_no_public_names_and_never_goes_live():
    p = sp.plan_for(_cfg(env="test", rows=ROWS), label="T", has_token=True,
                    was_live=("shop.example.org",))
    assert p.external == () and not p.go_live_default
    assert "test mesh is never published" in p.go_live_blocker


@pytest.mark.parametrize(("has_token", "was_live", "default", "blocker"), [
    (False, (), False, "No tunnel token"),
    (True, (), False, ""),
    (True, ("shop.example.org",), True, ""),
])
def test_the_go_live_plan_follows_the_token_and_the_last_go_live(
        has_token, was_live, default, blocker):
    p = sp.plan_for(_cfg(rows=ROWS), label="Shop", has_token=has_token,
                    was_live=was_live)
    assert p.go_live_default is default
    assert (blocker in p.go_live_blocker) if blocker else p.go_live_blocker == ""
    if not blocker:
        assert p.go_live_domains == ("shop.example.org", "blog.example.org")


def test_a_domain_with_go_live_configured_starts_ticked_without_having_gone_live_before():
    rows = ({"name": "shop.example.org", "optional_services": [], "go_live": "cloudflare-tunnel"},
            {"name": "blog.example.org", "optional_services": []})
    p = sp.plan_for(_cfg(rows=rows), label="Shop", has_token=True)
    assert p.go_live_default is True, "configured go-live is the consent: ticked by default"
    # no configuration, no history: still not ticked (the old behaviour)
    q = sp.plan_for(_cfg(rows=ROWS), label="Shop", has_token=True)
    assert q.go_live_default is False
    # a missing tunnel token still blocks it, with its reason
    r = sp.plan_for(_cfg(rows=rows), label="Shop", has_token=False)
    assert r.go_live_needs_token is True, "configured but no token: the dialog asks for it"
    # a test mesh is never published, configured or not
    t = sp.plan_for(_cfg(env="test", rows=rows), label="T", has_token=True)
    assert t.go_live_default is False


def test_configured_go_live_without_a_saved_token_asks_for_it_instead_of_blocking():
    rows = ({"name": "shop.example.org", "optional_services": [], "go_live": "cloudflare-tunnel"},)
    p = sp.plan_for(_cfg(rows=rows), label="Shop", has_token=False)
    assert p.go_live_needs_token is True and p.go_live_blocker == ""
    assert p.go_live_default is True
    # saved already: nothing to ask
    q = sp.plan_for(_cfg(rows=rows), label="Shop", has_token=True)
    assert q.go_live_needs_token is False
    # not configured: the old blocker stays and nothing is asked for
    r = sp.plan_for(_cfg(rows=ROWS), label="Shop", has_token=False)
    assert r.go_live_needs_token is False and "No tunnel token" in r.go_live_blocker


def test_live_now_is_said_with_its_names():
    p = sp.plan_for(_cfg(rows=ROWS), label="Shop", has_token=True,
                    live=dg.LiveState(True, "connected", ("shop.example.org",)))
    assert p.live_now and p.live_domains == ("shop.example.org",) and p.go_live_default


def test_each_domain_the_form_changed_since_saved_is_marked():
    saved = _cfg(rows=ROWS)
    form_rows = (ROWS[0], {"name": "blog.example.org", "optional_services": ["wiki"]},
                 {"name": "new.example.org", "optional_services": []})
    form = _cfg(rows=form_rows)
    # the SAVED record starts: the form's changes are marked, the new row is not part of it
    p = sp.plan_for(saved, label="Shop", saved=saved, form=form)
    marks = {d.name: d.changed for d in p.domains}
    assert marks["blog.example.org"] == "services changed on the form since saved"
    assert marks["dev.shop.test"] == "removed on the form since saved"
    assert marks["new.example.org"].endswith("not part of this start")
    assert marks["shop.example.org"] == ""
    assert "new.example.org" not in p.go_live_domains
    assert p.changed_fields and p.has_record
    # the FORM starts: the new row is part of it, marked as added
    q = sp.plan_for(form, label="Shop", saved=saved, form=form)
    assert {d.name: d.changed for d in q.domains}["new.example.org"] == \
        "added on the form since saved"


def test_a_never_saved_mesh_has_no_record_and_no_marks():
    p = sp.plan_for(_cfg(rows=ROWS), label="Shop")
    assert not p.has_record and p.changed_fields == ()
    assert all(d.changed == "" for d in p.domains)


def test_the_last_started_name_is_kept_per_checkout(tmp_path):
    a, b = tmp_path / "a", tmp_path / "b"
    a.mkdir(), b.mkdir()
    assert sp.last_started(a) == ""
    sp.record_started(a, "  Shop \n mesh ")
    assert sp.last_started(a) == "Shop mesh" and sp.last_started(b) == ""
    assert not (a / "tests").exists(), "nothing is written into the checkout"


# ── the dialog ─────────────────────────────────────────────────────────────────────

@pytest.fixture(scope="session")
def qapp():
    QtWidgets = pytest.importorskip("PySide6.QtWidgets")  # the plain pytest job has no Qt
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-start-dialog-tests"]))


def _choices(**plan_kw):
    from hugmesh_studio.gui.pages._start_mesh_dialog import StartChoice
    saved = _cfg(rows=ROWS)
    form = _cfg(rows=(ROWS[0], {"name": "blog.example.org", "optional_services": ["wiki"]}))
    return [
        StartChoice("form", "The mesh on the form: Shop (changed since saved)",
                    sp.plan_for(form, label="Shop", saved=saved, form=form, **plan_kw)),
        StartChoice("rec1", "Saved mesh: Shop (saved)",
                    sp.plan_for(saved, label="Shop", saved=saved, form=form, **plan_kw)),
        StartChoice("rec2", "Saved mesh: Old (saved)",
                    sp.plan_for(_cfg(env="test"), label="Old"),
                    refusal="Its images are gone; rebuild them first."),
    ]


def _shot(widget, name):
    d = os.environ.get("HUGMESH_START_DIALOG_SHOT")
    if d:
        widget.grab().save(os.path.join(d, f"{name}.png"))


def test_the_dialog_says_what_runs_and_what_starts(qapp):
    from hugmesh_studio.gui.pages._start_mesh_dialog import StartMeshDialog
    dlg = StartMeshDialog(_choices(), running_text="Running now: no mesh",
                          selected="rec1")
    assert dlg.running_label.text() == "Running now: no mesh"
    assert dlg.chosen_key() == "rec1" and dlg.start_btn.text() == "Start Shop"
    texts = [lbl.text() for lbl in dlg.body.findChildren(type(dlg.running_label))]
    assert "On this computer (internal):" in texts and "Public (external):" in texts
    assert "• https://localhost:8488 (the front door)" in texts
    assert "• shop.example.org" in texts and "• blog.example.org" in texts
    # services as saved: ticked and not choosable here
    assert dlg.service_boxes and all(b.isChecked() and not b.isEnabled()
                                     for b in dlg.service_boxes)
    assert sorted(b.text() for b in dlg.service_boxes) == ["chat", "chat", "wiki"]
    # the domain the form changed carries the mark, in amber
    changed = dlg.body.findChildren(type(dlg.running_label), "start_mesh_domain_changed")
    assert [c.text() for c in changed] == [
        "blog.example.org  (services changed on the form since saved)",
        "dev.shop.test  (removed on the form since saved)"]
    assert "#b26a00" in changed[0].styleSheet()
    assert any("Start runs the SAVED settings" in t for t in texts)
    dlg.resize(620, 640)
    dlg.show()
    qapp.processEvents()
    for w in (dlg.running_label, dlg.mesh_combo, dlg.go_live_check, dlg.start_btn):
        r = w.geometry()
        assert r.height() > 0 and dlg.rect().contains(w.mapTo(dlg, w.rect().topLeft())), w
    _shot(dlg, "start-mesh-dialog")
    dlg.close()


def test_a_refused_choice_says_why_and_cannot_start(qapp):
    from hugmesh_studio.gui.pages._start_mesh_dialog import StartMeshDialog
    dlg = StartMeshDialog(_choices(), running_text="Running now: no mesh")
    assert dlg.chosen_key() == "form" and dlg.start_btn.isEnabled()
    assert any("Start runs the form as it is now" in lbl.text()
               for lbl in dlg.body.findChildren(type(dlg.running_label)))
    dlg.mesh_combo.setCurrentIndex(2)
    assert not dlg.start_btn.isEnabled()
    assert dlg.refusal_label.text() == "Its images are gone; rebuild them first."
    assert not dlg.go_live_check.isEnabled(), "a test mesh never goes live"


def test_going_live_after_the_start_needs_the_statement(qapp):
    from hugmesh_studio.gui.pages._start_mesh_dialog import StartMeshDialog
    dlg = StartMeshDialog(_choices(has_token=True, was_live=("shop.example.org",)),
                          running_text="Running now: no mesh", selected="rec1")
    assert dlg.go_live_check.isEnabled() and dlg.go_live_check.isChecked(), \
        "it was live before, so its plan is preselected"
    assert "publish shop.example.org, blog.example.org" in dlg.go_live_check.text()
    assert not dlg.start_btn.isEnabled() and dlg.go_live_domains() == ()
    dlg.statement.setChecked(True)
    assert dlg.start_btn.isEnabled()
    assert dlg.go_live_domains() == ("shop.example.org", "blog.example.org")
    dlg.go_live_check.setChecked(False)
    assert dlg.start_btn.isEnabled() and dlg.go_live_domains() == ()


def test_a_configured_go_live_with_no_saved_token_asks_for_it_in_the_dialog(qapp):
    from hugmesh_studio.gui.pages._start_mesh_dialog import StartChoice, StartMeshDialog
    rows = ({"name": "shop.example.org", "optional_services": [], "go_live": "cloudflare-tunnel"},)
    plan = sp.plan_for(_cfg(rows=rows), label="Shop", has_token=False)
    dlg = StartMeshDialog([StartChoice("form", "Shop", plan)], running_text="Running now: no mesh")
    assert dlg.go_live_check.isEnabled() and dlg.go_live_check.isChecked()
    assert not dlg.token_edit.isHidden(), "the token is asked for here, once"
    assert not dlg.start_btn.isEnabled(), "no statement, no token yet"
    dlg.statement.setChecked(True)
    assert not dlg.start_btn.isEnabled(), "still needs the token"
    dlg.token_edit.setText("tok-abc")
    assert dlg.start_btn.isEnabled() and dlg.go_live_token() == "tok-abc"
    dlg.go_live_check.setChecked(False)
    assert dlg.go_live_token() == "" and dlg.start_btn.isEnabled()


# ── the page ───────────────────────────────────────────────────────────────────────

from test_docker_golive import lm_page  # noqa: E402,F401 - the page fixture, shared


class _Answer:
    """A Start dialog that answers as told and remembers what it was shown."""
    key = "form"
    publish: tuple = ()
    accept = True
    seen = None

    lane = "docker"
    addons = None

    def __init__(self, choices, *, running_text, selected="", parent=None, **kw):
        _Answer.seen = types.SimpleNamespace(choices=choices, running_text=running_text,
                                             selected=selected, **kw)

    def chosen_lane(self):
        return self.lane

    def chosen_addons(self):
        return dict(self.addons or {})

    def exec(self):
        from hugmesh_studio.gui.qt import QtWidgets
        return (QtWidgets.QDialog.DialogCode.Accepted if self.accept
                else QtWidgets.QDialog.DialogCode.Rejected)

    def chosen_key(self):
        return self.key

    def go_live_domains(self):
        return self.publish


def _answer(monkeypatch, page, **kw):
    cls = type("_A", (_Answer,), dict(kw))
    monkeypatch.setattr(page, "start_dialog_cls", cls)
    return cls


def _launches(monkeypatch, page):
    launched = []

    def fake(label, *a, **k):
        launched.append(label)
        page._running = True
    monkeypatch.setattr(page, "_launch", fake)
    return launched


def _passes_gates(monkeypatch, page):
    from hugmesh_studio.core import local_mesh_bootstrap as lmb
    monkeypatch.setattr(page, "_domain_row_problems", lambda: [])
    monkeypatch.setattr(page, "_domain_services_refusal", lambda: "")
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "validate", lambda self: [])


def test_cancel_in_the_dialog_starts_nothing(lm_page, monkeypatch):
    launched = _launches(monkeypatch, lm_page)
    _passes_gates(monkeypatch, lm_page)
    _answer(monkeypatch, lm_page, accept=False)
    lm_page._running = False
    lm_page._bootstrap_up()
    assert launched == []
    assert _Answer.seen.choices[0].key == "form" and _Answer.seen.selected == "form"


def test_start_names_the_mesh_that_runs_and_goes_live_once_it_is_up(
        lm_page, monkeypatch):
    from hugmesh_studio.gui.pages import localmesh as localmesh_mod
    launched = _launches(monkeypatch, lm_page)
    _passes_gates(monkeypatch, lm_page)
    monkeypatch.setattr(lm_page, "_form_mesh_label", lambda: "Shop")
    _answer(monkeypatch, lm_page, publish=("shop.example.org",))
    lm_page._running = False
    lm_page._bootstrap_up()
    assert launched == ["Bootstrapping"]
    assert lm_page._go_live_after_start == ("shop.example.org",)
    assert sp.last_started(lm_page.generator_dir) == "Shop"
    # the mesh answers as running: "Running now" names it, and the go-live runs ONCE
    monkeypatch.setattr(dg, "has_token", lambda gen: True)
    monkeypatch.setattr(dg, "read_state", lambda *a, **k: dg.LiveState(False, "No tunnel."))
    ran = []
    monkeypatch.setattr(lm_page, "_run_tunnel", lambda argv, env, what: ran.append(env))
    lm_page._running = False
    lm_page._on_mesh_state(True, "up")
    lm_page.settle()
    assert lm_page.running_now.text() == "Running now: Shop"
    assert len(ran) == 1 and ran[0]["STACK_TUNNEL_DOMAINS"] == "shop.example.org"
    assert ran[0]["STACK_TUNNEL_ACCESS_CONFIRMED"] == "1"
    lm_page._on_mesh_state(True, "up")
    lm_page.settle()
    assert len(ran) == 1, "a second running answer does not publish again"
    assert localmesh_mod.LocalMeshPage.start_dialog_cls is not None


def test_a_refused_start_never_goes_live_later(lm_page, monkeypatch):
    launched = _launches(monkeypatch, lm_page)
    monkeypatch.setattr(lm_page, "_domain_row_problems", lambda: ["row 2: bad"])
    _answer(monkeypatch, lm_page, publish=("shop.example.org",))
    lm_page._running = False
    lm_page._bootstrap_up()
    assert launched == [] and lm_page._go_live_after_start == ()


def test_a_failed_start_drops_its_go_live(lm_page, monkeypatch):
    lm_page._go_live_after_start = ("shop.example.org",)
    lm_page._running = True
    lm_page._verb_done(False)
    assert lm_page._go_live_after_start == ()


def test_a_running_mesh_refuses_the_form_in_the_dialog(lm_page, monkeypatch):
    lm_page._mesh_up = True
    choices, selected = lm_page._start_choices()
    assert selected == "form" and "stop it first" in choices[0].refusal


def test_a_saved_choice_routes_to_the_saved_start(lm_page, monkeypatch):
    from hugmesh_studio.core import saved_meshes as sm
    rec = types.SimpleNamespace(id="rec1", label="Shop", config=_cfg(rows=ROWS))
    monkeypatch.setattr(lm_page.saved_meshes, "records", lambda: [rec])
    monkeypatch.setattr(lm_page.saved_meshes, "plan_of",
                        lambda rid: sm.RestorePlan(sm.MODE_START, "Start", (), "start"))
    started = []
    monkeypatch.setattr(lm_page, "_start_saved", lambda r, mode: started.append((r.id, mode)))
    _answer(monkeypatch, lm_page, key="rec1")
    lm_page._running = False
    lm_page._bootstrap_up()
    assert started == [("rec1", sm.MODE_START)]



# ── the lanes (operator 2026-12-20): where the mesh runs, and its options, in the menu ──

def test_the_dialog_lists_three_lanes_and_greys_qemu_with_its_reason(qapp):
    from hugmesh_studio.gui.pages._start_mesh_dialog import DEFAULT_LANES, StartMeshDialog
    addons = [("metrics-server", "Metrics server", True, "tip"), ("keda", "KEDA", False, "")]
    dlg = StartMeshDialog(_choices(), running_text="Running now: no mesh", kind_addons=addons)
    keys = [dlg.lane_combo.itemData(i) for i in range(dlg.lane_combo.count())]
    assert keys == ["docker", "kind", "qemu"] == [ln.key for ln in DEFAULT_LANES]
    qemu = dlg.lane_combo.model().item(2)
    assert not qemu.isEnabled() and "Mesh emulation" in dlg.lane_combo.itemData(2, 3)
    assert dlg.chosen_lane() == "docker" and dlg.addons_box.isHidden()
    dlg.lane_combo.setCurrentIndex(1)
    assert dlg.chosen_lane() == "kind" and not dlg.addons_box.isHidden()
    assert "Kubernetes" in dlg.lane_note.text()
    dlg.addon_boxes["keda"].setChecked(True)
    assert dlg.chosen_addons() == {"metrics-server": True, "keda": True}
    dlg.resize(620, 640)
    d = os.environ.get("HUGMESH_DOCKER_GOLIVE_SHOT")
    if d:
        dlg.grab().save(os.path.join(d, "start-dialog-kind.png"))


def test_a_kind_start_runs_the_devops_lane_and_keeps_the_addons(lm_page, monkeypatch):
    started = []
    monkeypatch.setattr(lm_page, "_devops_up", lambda: started.append("kind"))
    monkeypatch.setattr(lm_page, "_start_chosen", lambda key: started.append(("docker", key)))
    slug = next(iter(lm_page.kind_addon_boxes))
    was = lm_page.kind_addon_boxes[slug].isChecked()
    _answer(monkeypatch, lm_page, key="form", publish=(), lane="kind",
            addons={slug: not was})
    lm_page._bootstrap_up()
    assert started == ["kind"]
    assert lm_page.kind_addon_boxes[slug].isChecked() is (not was)
    assert _Answer.seen.lanes and _Answer.seen.kind_addons
    assert lm_page._last_start_lane == "kind"


def test_the_addon_boxes_are_not_among_the_buttons(lm_page):
    for box in lm_page.kind_addon_boxes.values():
        assert box.isHidden()


def test_the_everything_box_ticks_every_addon_and_unticking_restores_the_choice(qapp):
    from hugmesh_studio.gui.pages._start_mesh_dialog import StartMeshDialog
    addons = [("forum", "Forum", False, ""), ("games", "Games", False, ""), ("metrics-server", "Metrics", True, "")]
    dlg = StartMeshDialog(_choices(), running_text="Running now: no mesh", kind_addons=addons)
    assert dlg.chosen_addons() == {"forum": False, "games": False, "metrics-server": True}
    dlg.all_addons_box.setChecked(True)
    assert all(dlg.chosen_addons().values())
    dlg.all_addons_box.setChecked(False)
    assert dlg.chosen_addons() == {"forum": False, "games": False, "metrics-server": True}
