"""RESTART a mesh made before — the window's half (the operator, 2026-12-28).

"there's no quick way to restart a prior created mesh and that should be with the
local mesh options of join and generate in the studio and despite this it's been
unable to restart the prior local mesh"

Pinned here:

* the choice screen's THIRD card routes to ``LocalMeshRestartPage`` and then straight
  to Bring-up and monitor — no generate step applies — and Back keeps the pick;
* the Restart step lists the saved records with what Restart does NOW (the SAME plans
  the Saved meshes table holds, re-rendered when they change), and its one button is
  enabled exactly when ``RestorePlan.can_restart`` says so, with the reason otherwise;
* pressing it goes through ``_start_saved(..., restart=True)``, which launches
  ``boot.restart_saved`` and — unlike a Start — does not refuse a running copy of
  this checkout's mesh; a Start still does;
* the list and the button are on screen at the wizard's default size (geometry, not
  only the model);
* a mesh 'Start a mesh…' brings up from the form is SAVED once it is up (before this
  it left no record, so there was nothing to restart in the next session), and a
  record the form still matches is refreshed in place, never a different one.
"""
import os
import socket

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

pytest.importorskip("hugmesh_studio.gui.qt",
                    reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio.core import saved_meshes as sm                 # noqa: E402
from hugmesh_studio.core.local_mesh_bootstrap import (               # noqa: E402
    LocalMeshBootstrap, LocalMeshBootstrapConfig)
from hugmesh_studio.core.platform_info import HostInfo              # noqa: E402
from hugmesh_studio.gui import wizard as wizard_mod                 # noqa: E402
from hugmesh_studio.gui.pages import localmesh as localmesh_mod     # noqa: E402
from hugmesh_studio.gui.pages import localmesh_choice as choice_mod  # noqa: E402
from hugmesh_studio.gui.qt import QtCore, QtWidgets                 # noqa: E402

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)

HOST = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True,
                has_kvm=False, is_root=False, builder_image="hugmesh-builder")

GENERATE_STEPS = {"LocalMeshEnvPage", "LocalMeshDomainsPage",
                  "LocalMeshDomainServicesPage", "LocalMeshServicesPage",
                  "LocalMeshSourcePage", "LocalMeshIdpPage", "LocalMeshOverlayPage",
                  "LocalMeshReviewPage", "LocalMeshJoinPage"}


@pytest.fixture(autouse=True)
def _pinned_host(monkeypatch):
    monkeypatch.setattr(wizard_mod, "detect",
                        lambda builder_image="hugmesh-builder": HOST)


@pytest.fixture(autouse=True)
def _quiet_probes(monkeypatch):
    """No docker here: the page's own probes do nothing, and each test feeds the
    saved-mesh facts it wants through ``apply_probe``."""
    monkeypatch.setattr(localmesh_mod.LocalMeshPage, "_probe_mesh_state",
                        lambda self: None)
    monkeypatch.setattr(localmesh_mod.LocalMeshPage, "_probe_saved",
                        lambda self, recs=None: None)


@pytest.fixture(scope="session")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-tests"]))


@pytest.fixture
def wiz(qapp):
    w = wizard_mod.StudioWizard(GENERATOR_DIR)
    w.show()
    yield w
    w.close()
    w.deleteLater()


def _save(label, rec_id, **kw):
    cfg = sm.config_for_record(LocalMeshBootstrapConfig())
    rec = sm.SavedMesh(id=rec_id, label=label, generator_dir=GENERATOR_DIR,
                       hostname=socket.gethostname(), config=dict(cfg),
                       volumes={"inventory": [{"name": f"hugmesh-local_v{i}"}
                                              for i in range(4)]},
                       last_seen={"compose_running": True}, **kw)
    sm.save(rec)
    return rec


def _to_choice(wiz):
    wiz.next()
    mode = wiz.currentPage()
    mode._buttons["localmesh"].setChecked(True)
    mode._on_mode_toggled()
    wiz.next()
    page = wiz.currentPage()
    assert isinstance(page, choice_mod.LocalMeshChoicePage)
    return page


def _to_restart(wiz):
    page = _to_choice(wiz)
    page._buttons["restart"].setChecked(True)
    wiz.next()
    step = wiz.currentPage()
    assert type(step).__name__ == "LocalMeshRestartPage", type(step).__name__
    return step, wiz.localmesh_page


def _facts(rec, **over):
    f = dict(volumes_present=True, images_present=True, creds_match=True,
             mesh_running=False, source_ok=True, _updated=rec.updated)
    f.update(over)
    return f


# ── 1. routing ───────────────────────────────────────────────────────────────────
def test_restart_card_goes_to_the_restart_step_then_the_monitor(wiz):
    _step, _ctl = _to_restart(wiz)
    assert wiz.localmesh_restart_selected is True
    assert wiz.localmesh_join_selected is False
    seen = []
    for _ in range(6):
        seen.append(type(wiz.currentPage()).__name__)
        before = wiz.currentId()
        wiz.next()
        if wiz.currentId() == before:
            break
    assert seen[0] == "LocalMeshRestartPage"
    assert seen[1] == "LocalMeshPage"
    assert not GENERATE_STEPS & set(seen)


def test_back_keeps_the_restart_pick_and_generate_clears_it(wiz):
    _to_restart(wiz)
    wiz.back()
    page = wiz.currentPage()
    assert isinstance(page, choice_mod.LocalMeshChoicePage)
    page.initializePage()
    assert page._selected() == "restart"
    page._buttons["generate"].setChecked(True)
    wiz.next()
    assert wiz.localmesh_restart_selected is False
    assert type(wiz.currentPage()).__name__ == "LocalMeshEnvPage"


# ── 2. the list and the button ───────────────────────────────────────────────────
def test_the_list_shows_each_record_and_what_restart_does(wiz):
    a = _save("first mesh", "20261220-000000-aaaaaa")
    b = _save("second mesh", "20261224-000000-bbbbbb")
    _step, ctl = _to_restart(wiz)
    ctl.saved_meshes.refresh()
    ctl.saved_meshes.apply_probe({a.id: _facts(a, mesh_running=True),
                                  b.id: _facts(b)})
    texts = [ctl.restart_list.item(i).text() for i in range(ctl.restart_list.count())]
    assert len(texts) == 2
    by = {t.split(" — ", 1)[0]: t for t in texts}
    assert "stops it" in by["first mesh"]
    assert "reattaches its data" in by["second mesh"]
    assert ctl.restart_empty.isHidden()


def test_the_button_follows_can_restart_with_the_reason(wiz):
    a = _save("first mesh", "20261220-000000-aaaaaa")
    _step, ctl = _to_restart(wiz)
    ctl.saved_meshes.refresh()
    # not probed yet: unknown is not a yes
    ctl._refresh_restart_list()
    assert ctl.restart_btn.isEnabled() is False
    ctl.saved_meshes.apply_probe({a.id: _facts(a, mesh_running=None)})
    assert ctl.restart_btn.isEnabled() is False
    assert "Docker did not answer" in ctl.restart_btn.toolTip()
    ctl.saved_meshes.apply_probe({a.id: _facts(a, mesh_running=True)})
    assert ctl.restart_btn.isEnabled() is True
    assert "stops it" in ctl.restart_btn.toolTip()


def test_no_records_says_how_to_get_one(wiz):
    _step, ctl = _to_restart(wiz)
    ctl.saved_meshes.refresh()
    ctl._refresh_restart_list()
    assert ctl.restart_list.count() == 0
    assert not ctl.restart_empty.isHidden()
    assert ctl.restart_btn.isEnabled() is False


def test_pressing_restart_runs_the_saved_start_as_a_restart(wiz, monkeypatch):
    a = _save("first mesh", "20261220-000000-aaaaaa")
    _step, ctl = _to_restart(wiz)
    ctl.saved_meshes.refresh()
    ctl.saved_meshes.apply_probe({a.id: _facts(a, mesh_running=True)})
    calls = []
    monkeypatch.setattr(ctl, "_start_saved",
                        lambda rec, mode, restart=False: calls.append(
                            (rec.id, mode, restart)))
    ctl.restart_btn.click()
    assert calls == [(a.id, sm.MODE_START, True)]


def _launch_spy(ctl, monkeypatch):
    launched = []
    refused = []
    monkeypatch.setattr(ctl, "_launch",
                        lambda label, fn, **kw: launched.append((label, fn)))
    monkeypatch.setattr(ctl, "_refuse", refused.append)
    monkeypatch.setattr(ctl, "_saved_domain_services_refusal", lambda rec, cfg: "")
    monkeypatch.setattr(ctl, "look_css_and_error", lambda: ("", ""))
    monkeypatch.setattr(LocalMeshBootstrap, "validate", lambda self: [])
    return launched, refused


def test_a_restart_is_not_refused_over_a_running_mesh_and_runs_restart_saved(
        wiz, monkeypatch):
    a = _save("first mesh", "20261220-000000-aaaaaa")
    _step, ctl = _to_restart(wiz)
    launched, refused = _launch_spy(ctl, monkeypatch)
    ran = []
    monkeypatch.setattr(LocalMeshBootstrap, "restart_saved",
                        lambda self, rec, on_line=None, cancel=None:
                        ran.append(rec.id) or (True, []))
    ctl._mesh_up = True
    ctl._start_saved(a, sm.MODE_START, restart=True)
    assert refused == []
    assert [lbl for lbl, _fn in launched] == ["Restarting saved mesh first mesh"]
    launched[0][1](None, None)
    assert ran == [a.id]


def test_a_start_over_a_running_mesh_still_refuses(wiz, monkeypatch):
    a = _save("first mesh", "20261220-000000-aaaaaa")
    _step, ctl = _to_restart(wiz)
    launched, refused = _launch_spy(ctl, monkeypatch)
    ctl._mesh_up = True
    ctl._start_saved(a, sm.MODE_START)
    assert launched == []
    assert refused and "stop it first" in refused[0]


# ── 3. on screen ─────────────────────────────────────────────────────────────────
def test_the_list_and_button_are_on_screen_at_the_default_size(wiz, qapp):
    a = _save("first mesh", "20261220-000000-aaaaaa")
    step, ctl = _to_restart(wiz)
    ctl.saved_meshes.refresh()
    ctl.saved_meshes.apply_probe({a.id: _facts(a)})
    qapp.processEvents()
    for w in (ctl.restart_list, ctl.restart_btn):
        assert w.isVisible(), w.objectName()
        assert w.width() > 40 and w.height() > 10, w.objectName()
        top_left = w.mapTo(step, QtCore.QPoint(0, 0))
        assert 0 <= top_left.x() and top_left.x() + w.width() <= step.width()


# ── 4. a mesh started from the form is saved once it is up ───────────────────────
def _fake_capture(monkeypatch):
    seen = []

    def capture(gen, cfg, node, boot, *, label="", copy_credentials=False,
                overwrite=None, **kw):
        seen.append(dict(label=label, copy=copy_credentials,
                         target=getattr(overwrite, "id", None)))
        rec = sm.SavedMesh(id=getattr(overwrite, "id", "") or sm.new_id(),
                           label=label, generator_dir=gen,
                           hostname=socket.gethostname(),
                           config=sm.config_for_record(cfg))
        return rec
    monkeypatch.setattr(sm, "capture", capture)
    return seen


def test_an_unsaved_form_start_is_saved_as_a_new_record(wiz, monkeypatch):
    ctl = wiz.localmesh_page
    ctl.saved_meshes.refresh()
    seen = _fake_capture(monkeypatch)
    boot = LocalMeshBootstrap(GENERATOR_DIR, ctl.collect_bootstrap())
    lines, out = [], {}
    ctl._record_after_up(boot)(lines.append, out)
    assert len(seen) == 1
    assert seen[0]["target"] is None and seen[0]["label"] and seen[0]["copy"] is False
    assert out["id"] and sm.find(out["id"]) is not None     # written to disk
    assert any("saved it as" in ln and "restarted later" in ln for ln in lines)


def test_a_record_the_form_matches_is_refreshed_in_place(wiz, monkeypatch):
    ctl = wiz.localmesh_page
    cfg = ctl._current_mesh_config()
    rec = sm.SavedMesh(id="20261220-000000-aaaaaa", label="kept name",
                       generator_dir=GENERATOR_DIR, hostname=socket.gethostname(),
                       config=dict(cfg))
    sm.save(rec)
    ctl.saved_meshes.refresh()
    seen = _fake_capture(monkeypatch)
    boot = LocalMeshBootstrap(GENERATOR_DIR, ctl.collect_bootstrap())
    lines, out = [], {}
    ctl._record_after_up(boot)(lines.append, out)
    assert seen == [dict(label="kept name", copy=False, target=rec.id)]
    assert out["id"] == rec.id
    assert any("refreshed its saved record" in ln for ln in lines)


def test_a_failed_capture_is_said_and_never_fails_the_start(wiz, monkeypatch):
    ctl = wiz.localmesh_page
    ctl.saved_meshes.refresh()

    def boom(*a, **k):
        raise OSError("docker went away")
    monkeypatch.setattr(sm, "capture", boom)
    boot = LocalMeshBootstrap(GENERATOR_DIR, ctl.collect_bootstrap())
    lines, out = [], {}
    ctl._record_after_up(boot)(lines.append, out)
    assert out == {}
    assert any("could not be saved" in ln and "docker went away" in ln
               for ln in lines)


@pytest.mark.parametrize("up_ok", [True, False])
def test_the_form_start_saves_only_after_a_successful_bring_up(wiz, monkeypatch, up_ok):
    ctl = wiz.localmesh_page
    ctl.saved_meshes.refresh()
    seen = _fake_capture(monkeypatch)
    launched = []
    monkeypatch.setattr(ctl, "_launch",
                        lambda label, fn, **kw: launched.append((label, fn)))
    monkeypatch.setattr(ctl, "_domain_row_problems", lambda: [])
    monkeypatch.setattr(ctl, "_domain_services_refusal", lambda: "")
    monkeypatch.setattr(ctl, "look_css_and_error", lambda: ("", ""))
    monkeypatch.setattr(LocalMeshBootstrap, "validate", lambda self: [])
    monkeypatch.setattr(LocalMeshBootstrap, "warnings", lambda self: [])
    monkeypatch.setattr(LocalMeshBootstrap, "up",
                        lambda self, on_line=None, cancel=None: (up_ok, []))
    ctl._start_chosen("form")
    assert [lbl for lbl, _fn in launched] == ["Bootstrapping"]
    ok, _log = launched[0][1](lambda _ln: None, None)
    assert ok is up_ok
    assert len(seen) == (1 if up_ok else 0)
