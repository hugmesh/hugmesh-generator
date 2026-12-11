"""The fleet window on a small screen (hugmesh-generator#690).

What a person saw: on a 1366x768 laptop at 125 % scaling (a 1092x614 logical screen)
the Studio's fleet window was taller than the screen, so its Back / Next row was off
screen. Two things held it there:

* a FLOOR: the window could not be resized below 829x705 (13.5 pt: 1199x877), because
  a QStackedWidget's minimum is the largest of ALL its pages' minimums and the steps
  did not scroll. Each step now sits in its own scroll area (``fleet._scrolled``), so
  the stack's minimum is a scroll area's, not the tallest step's;
* the OPENING SIZE: ``FleetWindow`` opened at a fixed 760x700 whatever the screen.
  It now opens at ``fleet.default_size(available screen)``, the wizard's clamp
  (``gui.wizard.medium_size``) applied to the fleet window's own preferred size.

So this file asserts, under Fusion at the default face and at 13.5 pt (what a forced
font DPI of 144 gives; see test_domain_services_selection_column.py for why a face and
not ``QT_FONT_DPI``):

* the window's minimum is at or under ``medium_size(1092x614)`` = 1004x564, it really
  resizes there, and Back / Next stay inside it on every step (red when the floor is
  back);
* it opens at 760x564 on that screen and never larger than the screen allows (red
  when the fixed 760x700 is back);
* ``default_size`` over the screens the wizard's clamp is measured on.

The style and the face are set on the window's own widget tree, never on the
application (test_fleet_window_layout.py's module doc says why).
"""
import os

import pytest

pytest.importorskip("hugmesh_studio.gui.qt",
                    reason="PySide6/PyQt6 not installed (GUI tests need a Qt binding)")

from hugmesh_studio.core import build_driver                              # noqa: E402
from hugmesh_studio.core.fleet import FleetDriver                         # noqa: E402
from hugmesh_studio.core.platform_info import HostInfo                    # noqa: E402
from hugmesh_studio.gui import wizard as wizard_mod                       # noqa: E402
from hugmesh_studio.gui.pages import fleet as fleet_mod                   # noqa: E402
from hugmesh_studio.gui.qt import QtCore, QtWidgets                       # noqa: E402

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)

HOST = HostInfo(os="linux", is_gentoo=True, has_docker=True, has_bash=True,
                has_kvm=False, is_root=True, builder_image="hugmesh-builder")

#: 1366x768 at 125 % scaling, as Qt reports it (the #690 laptop).
LAPTOP = QtCore.QRect(0, 0, 1092, 614)


@pytest.fixture(scope="session")
def qapp():
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-fleet-small-screen-tests"]))


def _events():
    QtWidgets.QApplication.processEvents()


def _rect_in(widget, frame):
    return QtCore.QRect(widget.mapTo(frame, QtCore.QPoint(0, 0)), widget.size())


def _restyle(win):
    for w in [win, *win.findChildren(QtWidgets.QWidget)]:
        w.setStyle(win._case_style)
    if win._case_pt:
        f = win.font()
        f.setPointSizeF(win._case_pt)
        win.setFont(f)


@pytest.fixture(params=[None, 13.5], ids=["Fusion-defaultpt", "Fusion-13.5pt"])
def window(request, qapp, monkeypatch):
    monkeypatch.setattr(build_driver, "detect",
                        lambda builder_image="hugmesh-builder": HOST)
    # The screen the window opens on is the #690 laptop's, not the offscreen 800x800.
    monkeypatch.setattr(wizard_mod, "_available_geometry", lambda: QtCore.QRect(LAPTOP))
    win = fleet_mod.FleetWindow(GENERATOR_DIR)
    p = win.page
    p.driver = FleetDriver(GENERATOR_DIR, HOST)
    p.driver._image_present = lambda: True
    p.driver.run = lambda *a, **k: 0
    style = QtWidgets.QStyleFactory.create("Fusion")
    assert style is not None
    win._case_style, win._case_pt = style, request.param
    _restyle(win)
    win.show()
    _events()
    _restyle(win)
    _events()
    yield win
    win.close()
    win.deleteLater()
    QtCore.QCoreApplication.sendPostedEvents(None, QtCore.QEvent.Type.DeferredDelete)
    _events()
    del style


def test_default_size_is_the_preferred_size_clamped_to_the_screen():
    q = QtCore.QSize
    assert fleet_mod.default_size(QtCore.QRect(0, 0, 1920, 1080)) == q(760, 700)
    assert fleet_mod.default_size(LAPTOP) == q(760, 564)
    assert fleet_mod.default_size(QtCore.QRect(0, 0, 1024, 600)) == q(760, 552)
    assert fleet_mod.default_size(QtCore.QRect(0, 0, 800, 800)) == q(736, 700)
    # the same margin as the wizard, so the two windows agree on a small screen
    assert (fleet_mod.default_size(LAPTOP).height()
            == wizard_mod.medium_size(LAPTOP).height())


def _back_and_next_inside_on_every_step(window, size):
    p = window.page
    for i in range(p.stack.count()):
        p._goto(i)
        _events()
        _restyle(window)
        _events()
        title = fleet_mod._STEP_TITLES[i]
        assert (window.width(), window.height()) == size, (
            f"step {i} {title!r} grew the window to {window.width()}x{window.height()}")
        for b in (p.back_btn, p.next_btn):
            assert window.rect().contains(_rect_in(b, window)), (
                f"step {i} {title!r}: {b.text()!r} is outside the window at "
                f"{_rect_in(b, window)}")


def test_the_window_opens_inside_the_laptop_screen(window):
    assert (window.width(), window.height()) == (760, 564)
    assert window.height() <= LAPTOP.height() and window.width() <= LAPTOP.width()
    _back_and_next_inside_on_every_step(window, (760, 564))


def test_the_window_shrinks_to_the_wizard_size_and_keeps_back_and_next_on_every_step(window):
    target = wizard_mod.medium_size(LAPTOP)
    assert (target.width(), target.height()) == (1004, 564)
    floor = window.minimumSizeHint().expandedTo(window.minimumSize())
    assert floor.width() <= target.width() and floor.height() <= target.height(), (
        f"the fleet window cannot shrink below {floor.width()}x{floor.height()}, "
        f"larger than {target.width()}x{target.height()} (#690's floor is back)")
    window.resize(target)
    _events()
    assert (window.width(), window.height()) == (target.width(), target.height())
    _back_and_next_inside_on_every_step(window, (target.width(), target.height()))
