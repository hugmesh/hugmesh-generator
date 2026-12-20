"""The wizard's left-hand step list: every step of the route (walked, current, still to
come greyed), one click back, forward only to a step reached before, collapsible."""
import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")

from hugmesh_studio.core.platform_info import HostInfo           # noqa: E402
from hugmesh_studio.gui import wizard as wizard_mod              # noqa: E402
from hugmesh_studio.gui.qt import Qt, QtWidgets                  # noqa: E402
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


def _items(nav):
    return [nav.list.item(i) for i in range(nav.list.count())]


def _enabled(item):
    return bool(item.flags() & Qt.ItemFlag.ItemIsEnabled)


def test_it_lists_the_current_page_and_marks_it(wiz):
    nav = wiz.step_nav
    assert nav.list.currentItem().toolTip() == "You are here"
    assert nav.list.currentItem().data(Qt.ItemDataRole.UserRole) == wiz.currentId()


def test_it_lists_the_steps_still_to_come_greyed_and_not_clickable(wiz):
    """The operator's ask (2026-12-20): the menu was only breadcrumbs back; it shows
    every step now, the ones still to come greyed until Next reaches them."""
    nav = wiz.step_nav
    future = nav.future_ids()
    assert len(future) >= 3, "the start page has a whole route ahead of it"
    items = _items(nav)
    assert len(items) == len(nav.step_ids()) + len(future)
    ahead = items[len(nav.step_ids()):]
    assert [it.data(Qt.ItemDataRole.UserRole) for it in ahead] == future
    for it in ahead:
        assert not _enabled(it), it.text()
        assert it.toolTip().startswith("Still to come")
    # the titles are numbered straight through, walked and still to come alike
    assert [it.text().split(".")[0] for it in items] == \
        [str(n) for n in range(1, len(items) + 1)]
    # a greyed step does nothing when clicked
    here = wiz.currentId()
    nav._on_item(ahead[-1])
    assert wiz.currentId() == here


def test_the_forecast_is_the_route_next_actually_walks(wiz):
    """next_after() IS nextId() for the current page, so walking with Next must land on
    exactly the steps the list said were still to come, in that order (as long as no
    page on the way changes the route)."""
    nav = wiz.step_nav
    forecast = nav.future_ids()
    walked = []
    for _ in range(len(forecast)):
        before = wiz.currentId()
        wiz.next()
        if wiz.currentId() == before:
            break
        walked.append(wiz.currentId())
    if not walked:
        pytest.skip("the first page refuses Next without input on this host")
    assert walked == forecast[:len(walked)]


def test_walking_forward_moves_steps_behind_and_back_keeps_the_whole_list(wiz):
    nav = wiz.step_nav
    total = nav.list.count()
    _walk(wiz, 2)
    walked = len(nav.step_ids())
    if walked < 2:
        pytest.skip("the first pages refuse Next without input on this host")
    assert nav.list.count() == total            # the route is the same length
    wiz.back()
    assert len(nav.step_ids()) == walked - 1
    assert nav.list.count() == total


def test_a_step_reached_before_is_clickable_forward_after_going_back(wiz):
    """The lower-priority half of the ask: remember the steps already filled in and let
    the person go forward to them. Forward is pressing Next page by page."""
    nav = wiz.step_nav
    first = wiz.currentId()
    _walk(wiz, 2)
    target = wiz.currentId()
    if target == first:
        pytest.skip("the first page refuses Next without input on this host")
    assert nav.go_to(first) is True
    item = next(it for it in _items(nav) if it.data(Qt.ItemDataRole.UserRole) == target)
    assert _enabled(item)
    assert item.toolTip().startswith("Go forward")
    nav._on_item(item)
    assert wiz.currentId() == target


def test_it_never_walks_forward_through_a_page_whose_next_starts_work(wiz, monkeypatch):
    nav = wiz.step_nav
    first = wiz.currentId()
    _walk(wiz, 2)
    target = wiz.currentId()
    if target == first:
        pytest.skip("the first page refuses Next without input on this host")
    nav.go_to(first)
    monkeypatch.setattr(wiz, "no_jump_ids", lambda: {first})
    nav.refresh()
    assert nav.can_go_forward(target) is False
    assert nav.go_forward(target) is False
    assert wiz.currentId() == first
    item = next(it for it in _items(nav) if it.data(Qt.ItemDataRole.UserRole) == target)
    assert not _enabled(item)


def test_a_restart_forgets_the_steps_reached(wiz):
    nav = wiz.step_nav
    first = wiz.currentId()
    _walk(wiz, 2)
    target = wiz.currentId()
    if target == first:
        pytest.skip("the first page refuses Next without input on this host")
    wiz.restart()
    assert nav.can_go_forward(target) is False


def test_the_build_and_the_bring_up_are_never_walked_through(wiz):
    ids = wiz.no_jump_ids()
    for slug in ("build", "launch", "progress", "localmesh", "localmesh_join"):
        assert wiz._page_ids[slug] in ids, slug


def test_clicking_an_earlier_step_goes_back_to_it(wiz):
    nav = wiz.step_nav
    first = wiz.currentId()
    _walk(wiz, 2)
    if wiz.currentId() == first:
        pytest.skip("the first page refuses Next without input on this host")
    assert nav.go_to(first) is True
    assert wiz.currentId() == first


def test_it_never_jumps_to_an_unvisited_page(wiz):
    nav = wiz.step_nav
    unvisited = max(wiz.pageIds())
    here = wiz.currentId()
    assert nav.go_to(unvisited) is False
    assert nav.go_forward(unvisited) is False       # never reached: Next only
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
