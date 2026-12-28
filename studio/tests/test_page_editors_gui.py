"""The page editors' GitHub connection on the Studio's screens (hugmesh-generator#1609 phase 4).

The rules are tested Qt-free in tests/test_page_editors_check.py and tests/test_page_editors.py.
Pinned here is what only the real widgets can answer:

* the box on the Domain services step, under Public pages, sets ImageConfig.page_editors on a
  mesh flow (and only there), and never blanks a setting it was not filled from;
* the Docker route's step carries the setting into LocalMeshBootstrapConfig and back, so a
  saved mesh keeps it;
* the running mesh box shows what was set and the admin service's answer, off the GUI thread;
* both boxes fit the page at the wizard's default size (the looks rule: render and measure).

Nothing here touches the network: the check's runner is replaced.
"""
import os
import time
import types

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio.core import page_editors_check as pec            # noqa: E402
from hugmesh_studio.core.local_mesh_bootstrap import LocalMeshBootstrapConfig  # noqa: E402
from hugmesh_studio.core.platform_info import HostInfo               # noqa: E402
from hugmesh_studio.gui import wizard as wizard_mod                  # noqa: E402
from hugmesh_studio.gui.pages import _page_editors_box as box_mod    # noqa: E402
from hugmesh_studio.gui.pages import domain_services as page_mod     # noqa: E402
from hugmesh_studio.gui.pages import localmesh as lm_mod             # noqa: E402
from hugmesh_studio.gui.qt import QtWidgets                          # noqa: E402

from _helpers import (  # noqa: E402
    advance_to, check_worklist_rows, enable_additional_domains, pick_mode)

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)
FULL = {"org": "exampleorg", "pages_repo": "hugmesh-host-shell-{domain}", "settings_repo": "gitops"}
HOST = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True,
                has_kvm=False, is_root=False, builder_image="hugmesh-builder")


@pytest.fixture(autouse=True)
def _pinned_host(monkeypatch):
    monkeypatch.setattr(wizard_mod, "detect", lambda builder_image="hugmesh-builder": HOST)


@pytest.fixture(scope="module")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-page-editors"]))


@pytest.fixture
def wiz(qapp):
    w = wizard_mod.StudioWizard(GENERATOR_DIR)
    w.show()
    yield w
    w.close()
    w.deleteLater()


def _wait(qapp, cond, secs=10.0):
    end = time.monotonic() + secs
    while time.monotonic() < end:
        qapp.processEvents()
        if cond():
            return True
        time.sleep(0.01)
    return False


# ── the box itself ─────────────────────────────────────────────────────────────
def test_the_box_round_trips_the_setting_and_shows_the_connection(qapp, tmp_path):
    tok = tmp_path / "tok"
    tok.write_text("github_pat_NEVER_SHOWN", encoding="utf-8")
    box = box_mod.PageEditorsBox("docker")
    fired = []
    box.changed.connect(lambda: fired.append(1))
    raw = dict(FULL, token_file=str(tok))
    box.set_value(raw)
    assert fired == []                                   # a load is not an edit
    assert box.value() == raw
    text = box.connection.text()
    assert "exampleorg/hugmesh-host-shell-{domain}" in text and "exampleorg/gitops" in text
    assert "pull request" in text and str(tok) in text
    assert "github_pat_NEVER_SHOWN" not in text
    box.settings_repo.setText("")
    assert fired and "settings_repo" not in box.value()
    box.org.setText("-bad")
    assert "not a GitHub organisation" in box.connection.text()
    assert box.problems()


def test_an_image_box_takes_no_token_path_and_names_the_cluster_secret(qapp):
    box = box_mod.PageEditorsBox("image")
    assert box.token_file is None and box.token_browse is None
    box.set_value(dict(FULL, token_file="/srv/tok"))
    assert "token_file" not in box.value()
    assert pec.CLUSTER_SECRET in box.guidance.text()
    assert "Only select repositories" in box.guidance.text()


def test_an_empty_box_says_the_editors_stay_off(qapp):
    box = box_mod.PageEditorsBox("docker")
    assert box.value() == {}
    assert "Off." in box.connection.text()


# ── the image flow's Domain services step ──────────────────────────────────────
def _to_services(wiz):
    pick_mode(wiz, "mesh")
    wl = advance_to(wiz, wizard_mod.WorklistPage)
    check_worklist_rows(wl, "omnibus.x86")
    enable_additional_domains(wiz)
    dom = advance_to(wiz, wizard_mod.DomainsPage)
    dom._add("acme.example", "Acme")
    return advance_to(wiz, page_mod.DomainServicesPage)


def test_the_mesh_step_loads_and_records_the_setting(wiz):
    wiz.cfg.page_editors = dict(FULL)
    page = _to_services(wiz)
    box = page.page_editors_box
    assert not box.isHidden()
    assert box.value() == FULL
    box.settings_repo.setText("site-settings")
    assert page.validatePage()
    assert wiz.cfg.page_editors == dict(FULL, settings_repo="site-settings")
    # what the builder then gets: the --page-editors flag of phase 1
    assert "exampleorg/site-settings" in " ".join(wiz.cfg._page_editors_args())
    box.org.setText("")
    box.pages_repo.setText("")
    box.settings_repo.setText("")
    page.validatePage()
    assert wiz.cfg.page_editors == {}                    # emptied by hand: off


def test_a_record_before_the_step_was_shown_never_blanks_the_setting(wiz):
    page = wiz.page(wiz._page_ids["domain_services"])
    wiz.cfg.page_editors = dict(FULL)
    page.validatePage()                                  # collect_all() before any visit
    assert wiz.cfg.page_editors == FULL


def test_the_box_sits_under_public_pages_and_fits_the_page(wiz):
    page = _to_services(wiz)
    page.brand_tabs.setCurrentIndex(page_mod.TAB_SERVICES)
    wiz.resize(wiz.size())
    _wait(QtWidgets.QApplication.instance(), lambda: page.page_editors_box.isVisible(), 3)
    box = page.page_editors_box
    assert box.isVisible()
    parent = box.parentWidget()
    lay = parent.layout()
    idx = [lay.indexOf(w) for w in (page.pages_box, box, page.app_box)]
    assert -1 not in idx and idx[0] < idx[1] < idx[2]
    # never wider than its scroll area's viewport: no control off the right edge
    scroll = page._content_scroll
    assert box.geometry().right() <= scroll.viewport().width()
    for w in (box.org, box.pages_repo, box.settings_repo):
        assert w.width() > 120 and w.isVisible()
    if os.environ.get("HUGMESH_SHOT_DIR"):
        os.makedirs(os.environ["HUGMESH_SHOT_DIR"], exist_ok=True)
        scroll.ensureWidgetVisible(box)
        wiz.repaint()
        wiz.grab().save(os.path.join(os.environ["HUGMESH_SHOT_DIR"], "image-step.png"))
        box.grab().save(os.path.join(os.environ["HUGMESH_SHOT_DIR"], "image-box.png"))


def test_a_client_image_shows_no_page_editors_box(qapp):
    from hugmesh_studio.core.config import ImageConfig
    page = page_mod.DomainServicesPage(types.SimpleNamespace(cfg=ImageConfig(mode="cloud")))
    page._load_page_editors(ImageConfig(mode="cloud", page_editors=dict(FULL)))
    assert page.page_editors_box.isHidden()


# ── the Docker route ───────────────────────────────────────────────────────────
@pytest.fixture
def lm_page(qapp, tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    page = lm_mod.LocalMeshPage(types.SimpleNamespace(
        generator_dir=GENERATOR_DIR, localmesh_selected=True))
    page.mount_brand()
    return page


def test_the_docker_step_carries_the_setting_into_the_bootstrap_and_back(lm_page, tmp_path):
    box = lm_page.domain_services.page_editors_box
    assert box.lane == "docker" and box.token_file is not None
    assert lm_page.collect_bootstrap().page_editors == {}
    raw = dict(FULL, token_file=str(tmp_path / "tok"))
    box.set_value(raw)
    cfg = lm_page.collect_bootstrap()
    assert cfg.page_editors == raw
    # a saved mesh: the record's dict form, read back, applied to a fresh form
    back = LocalMeshBootstrapConfig.from_dict(cfg.to_dict())
    box.set_value({})
    lm_page.apply_bootstrap(back)
    assert box.value() == raw
    assert "exampleorg/gitops" in lm_page.page_editors_check.set_here.text()


def test_the_running_mesh_box_shows_the_admin_services_answer(lm_page, qapp):
    asked = []

    def runner(door, domain="", cafile=""):
        asked.append((door, domain))
        return pec.CheckResult.from_json({
            "mode": "pull-request", "credential": {"present": True, "source": "file"},
            "repos": [{"use": "pages", "repo": "exampleorg/p", "checked": True, "read": True,
                       "push": True, "pullRequests": True, "ok": True, "problem": ""}],
            "ok": True})

    chk = box_mod.PageEditorsCheckBox(setting=lambda: dict(FULL),
                                      front_door=lambda: ("https://localhost:8488", ""),
                                      runner=runner)
    assert "exampleorg/gitops" in chk.set_here.text()
    chk.domain.setText("a.example")
    chk.check_btn.click()
    assert not chk.check_btn.isEnabled()                 # one check at a time
    assert _wait(qapp, lambda: chk.check_btn.isEnabled())
    assert asked == [("https://localhost:8488", "a.example")]
    assert chk.state.text().startswith("The page editors can open pull requests on GitHub.")
    assert "Token: present, from a token file" in chk.state.text()
    assert _wait(qapp, lambda: not chk.busy())


def test_a_refused_check_is_said_inline(lm_page, qapp):
    chk = box_mod.PageEditorsCheckBox(
        setting=lambda: {}, front_door=lambda: ("https://localhost:8488", ""),
        runner=lambda door, domain="", cafile="": pec.CheckResult(error="the admin token is "
                                                                      "not a superadmin's (403)"))
    assert "Off." in chk.set_here.text()
    chk.check_btn.click()
    assert _wait(qapp, lambda: chk.check_btn.isEnabled())
    assert chk.state.text().startswith("Not checked: the admin token is not a superadmin's")


def test_a_runner_that_raises_never_leaves_the_button_dead(lm_page, qapp):
    def boom(door, domain="", cafile=""):
        raise RuntimeError("kaput")
    chk = box_mod.PageEditorsCheckBox(runner=boom)
    chk.check_btn.click()
    assert _wait(qapp, lambda: chk.check_btn.isEnabled())
    assert "the check could not run: kaput" in chk.state.text()


def test_the_local_mesh_page_has_the_running_mesh_box_wired_to_its_door(lm_page):
    chk = lm_page.page_editors_check
    door, _ca = lm_page._page_editors_door()
    assert door.startswith("https://localhost:")
    assert chk._front_door() == lm_page._page_editors_door()
    lm_page.domain_services.page_editors_box.set_value(FULL)
    chk.refresh()
    assert "exampleorg/hugmesh-host-shell-{domain}" in chk.set_here.text()
    if os.environ.get("HUGMESH_SHOT_DIR"):
        chk.resize(760, chk.sizeHint().height())
        chk.state.setText("\n".join(pec.describe(pec.CheckResult.from_json({
            "mode": "pull-request", "credential": {"present": True, "source": "file"},
            "repos": [{"use": "pages", "repo": "exampleorg/hugmesh-host-shell-a-example",
                       "checked": True, "read": True, "push": True, "pullRequests": True,
                       "ok": True, "problem": ""},
                      {"use": "settings", "repo": "exampleorg/gitops", "checked": True,
                       "read": True, "push": False, "pullRequests": True, "ok": False,
                       "problem": "GitHub says the token cannot push to exampleorg/gitops: "
                                  "it needs Contents read and write."}],
            "ok": False}))))
        chk.resize(760, chk.sizeHint().height())
        chk.grab().save(os.path.join(os.environ["HUGMESH_SHOT_DIR"], "check-box.png"))
        box = lm_page.domain_services.page_editors_box
        box.resize(760, box.sizeHint().height())
        box.grab().save(os.path.join(os.environ["HUGMESH_SHOT_DIR"], "docker-box.png"))
