"""Every Signal in the GUI comes from the Qt shim, never ``QtCore.Signal``.

``QtCore.Signal`` exists only in PySide6. Under the PyQt6 fallback the shim exposes
``pyqtSignal`` as ``Signal``, so three classes that spelled it ``QtCore.Signal`` made
``hugmesh_studio.gui.wizard`` fail to import there (found 2026-12-17: every GUI test file
errored at collection under PyQt6).
"""
from __future__ import annotations

import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1] / "hugmesh_studio"


def test_no_gui_module_uses_qtcore_signal_or_slot():
    bad = [f"{p.relative_to(ROOT)}:{n}"
           for p in ROOT.rglob("*.py")
           for n, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1)
           if re.search(r"\bQtCore\.(Signal|Slot|Property)\b", line)]
    assert not bad, f"use `from ..qt import Signal` (works under both bindings): {bad}"
