"""The wizard's left-hand step list: walked steps, one click back, collapsible."""
import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")

from hugmesh_studio.core.platform_info import HostInfo           # noqa: E402
from hugmesh_studio.gui import wizard as wizard_mod              # noqa: E402
from hugmesh_studio.gui.qt import QtWidgets                      # noqa: E402
from hugmesh_studio.gui.step_nav import StepNav                  # noqa: E402

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)
HOST = HostInfo(os="linux", is_gentoo=True, has_docker=False, has_bash=True,
                has_kvm=False, is_root=False, builder_image="hugmesh-builder")


@pytest.fixture(autouse=True)
def _pinned_host(monkeypatch):
    monkeypatch.setattr(wizard_mod, "detect", lambda builder_image="hugmesh-builder": HOST)


@pytest.fixture(scope="session")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-tests"]))


@pytest.fixture
def wiz(qapp):
    w = wizard_mod.StudioWizard(GENERATOR_DIR)
    w.restart()
    yield w
    w.close()
    w.deleteLater()


def _walk(w, n):
    """Advance up to n steps with next(); stop at a page that refuses."""
    for _ in range(n):
        before = w.currentId()
        w.next()
        if w.currentId() == before:
            break


def test_the_wizard_has_a_step_nav_as_its_side_widget(wiz):
    assert isinstance(wiz.step_nav, StepNav)
    assert wiz.sideWidget() is wiz.step_nav


def test_it_lists_the_current_page_and_marks_it(wiz):
    nav = wiz.step_nav
    assert nav.list.count() == 1
    assert nav.list.currentItem().toolTip() == "You are here"


def test_walking_forward_appends_steps_and_back_trims_them(wiz):
    nav = wiz.step_nav
    _walk(wiz, 2)
    walked = nav.list.count()
    if walked < 2:
        pytest.skip("the first pages refuse Next without input on this host")
    wiz.back()
    assert nav.list.count() == walked - 1


def test_clicking_an_earlier_step_goes_back_to_it(wiz):
    nav = wiz.step_nav
    first = wiz.currentId()
    _walk(wiz, 2)
    if wiz.currentId() == first:
        pytest.skip("the first page refuses Next without input on this host")
    assert nav.go_to(first) is True
    assert wiz.currentId() == first


def test_it_never_jumps_forward_or_to_an_unvisited_page(wiz):
    nav = wiz.step_nav
    unvisited = max(wiz.pageIds())
    here = wiz.currentId()
    assert nav.go_to(unvisited) is False
    assert nav.go_to(here) is False
    assert wiz.currentId() == here


def test_collapse_shrinks_it_to_a_rail_and_hides_the_list(wiz):
    nav = wiz.step_nav
    nav.set_collapsed(False)
    open_w = nav.width() or nav.maximumWidth()
    nav.set_collapsed(True)
    assert nav.list.isHidden()
    assert nav.maximumWidth() < open_w
    nav.toggle.click()
    assert nav.collapsed is False and not nav.list.isHidden()


def test_collapsing_gives_the_page_its_width_back(wiz):
    wiz.show()
    QtWidgets.QApplication.processEvents()
    nav = wiz.step_nav
    nav.set_collapsed(False)
    QtWidgets.QApplication.processEvents()
    open_page_w = wiz.currentPage().width()
    nav.set_collapsed(True)
    QtWidgets.QApplication.processEvents()
    assert wiz.currentPage().width() > open_page_w


def test_a_narrow_window_folds_the_list_and_a_wide_one_opens_it(qapp):
    """The page needs its width (the front-door state line is measured above the fold at
    640 px), so the list folds itself when the WINDOW is narrow, whatever the screen."""
    import time
    from hugmesh_studio.gui import wizard as wm
    from hugmesh_studio.gui.step_nav import NARROW_WINDOW_PX
    w = wm.StudioWizard(GENERATOR_DIR)
    w.show()
    for width, folded in ((NARROW_WINDOW_PX - 100, True), (NARROW_WINDOW_PX + 200, False)):
        w.resize(width, 700)
        end = time.monotonic() + 3
        while time.monotonic() < end and w.step_nav.collapsed != folded:
            qapp.processEvents(); time.sleep(0.01)
        assert w.step_nav.collapsed is folded, width
    # a very narrow window drops the list altogether, rail included
    from hugmesh_studio.gui.step_nav import HIDE_WINDOW_PX
    w.resize(HIDE_WINDOW_PX - 100, 700)
    end = time.monotonic() + 3
    while time.monotonic() < end and not w.step_nav.detached:
        qapp.processEvents(); time.sleep(0.01)
    assert w.step_nav.detached
    w.resize(NARROW_WINDOW_PX + 200, 700)
    end = time.monotonic() + 3
    while time.monotonic() < end and w.step_nav.detached:
        qapp.processEvents(); time.sleep(0.01)
    assert not w.step_nav.detached
    # a person who pressed the toggle is left alone
    w.step_nav.toggle.click()
    kept = w.step_nav.collapsed
    w.resize(NARROW_WINDOW_PX - 300, 700) if not kept else w.resize(NARROW_WINDOW_PX + 300, 700)
    for _ in range(30):
        qapp.processEvents(); time.sleep(0.01)
    assert w.step_nav.collapsed is kept
    w.close()
