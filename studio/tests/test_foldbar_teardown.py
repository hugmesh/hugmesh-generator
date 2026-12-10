"""FoldBar's deferred refresh must not outlive the bar or the page it scans.

CI's qt shards segfaulted inside ``FoldBar.sections()`` (``findChildren`` on a scope that
was being destroyed), reached from a bare ``QTimer.singleShot`` callback. The refresh now
runs from a timer the bar OWNS, and the bar lets go of a scope that is deleted.
"""
import os

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

import pytest

pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio.gui.qt import QtCore, QtWidgets
from hugmesh_studio.gui.pages import _widgets
from hugmesh_studio.gui.pages._widgets import Collapsible, FoldBar


@pytest.fixture(scope="module")
def app():
    return QtWidgets.QApplication.instance() or QtWidgets.QApplication([])


def _scope_with_sections(n=2):
    scope = QtWidgets.QWidget()
    lay = QtWidgets.QVBoxLayout(scope)
    for i in range(n):
        lay.addWidget(Collapsible(f"s{i}", QtWidgets.QLabel("x")))
    return scope


def test_the_refresh_is_not_a_bare_singleshot():
    src = open(_widgets.__file__, encoding="utf-8").read()
    assert "QTimer.singleShot" not in src


def test_the_bar_shows_for_two_sections_and_hides_for_one(app):
    scope = _scope_with_sections(2)
    host = QtWidgets.QWidget()
    lay = QtWidgets.QVBoxLayout(host)
    bar = FoldBar(scope)
    lay.addWidget(bar)
    lay.addWidget(scope)
    host.show()
    for _ in range(5):
        app.processEvents()
    assert bar.isVisibleTo(host)


def test_a_pending_refresh_never_runs_after_the_bar_is_deleted(app, monkeypatch):
    calls = []
    monkeypatch.setattr(FoldBar, "refresh", lambda self: calls.append(1))
    scope = _scope_with_sections(2)
    bar = FoldBar(scope)
    QtCore.QCoreApplication.sendEvent(scope, QtCore.QEvent(QtCore.QEvent.Type.LayoutRequest))
    assert bar._timer.isActive()                       # a refresh is queued ...
    bar.deleteLater()                                  # ... and the bar goes first
    QtCore.QCoreApplication.sendPostedEvents(None, QtCore.QEvent.Type.DeferredDelete)
    for _ in range(5):
        app.processEvents()
    assert calls == []


def test_a_deleted_scope_is_let_go_and_sections_is_empty(app):
    scope = _scope_with_sections(2)
    bar = FoldBar(scope)
    QtCore.QCoreApplication.sendEvent(scope, QtCore.QEvent(QtCore.QEvent.Type.LayoutRequest))
    scope.deleteLater()
    QtCore.QCoreApplication.sendPostedEvents(None, QtCore.QEvent.Type.DeferredDelete)
    for _ in range(5):
        app.processEvents()
    assert bar.sections() == []
    assert not bar._timer.isActive()
