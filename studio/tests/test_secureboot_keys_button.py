""""Make Secure Boot keys" button on the Build page (the operator's ask, 2026-12-14).

The Qt half of tests/test_secureboot_keys.py, in its own file so the Qt-free tests
there still run in the job that installs no Qt binding (hugmesh-generator#537).
"""
import os

import pytest

from hugmesh_studio.core import secureboot_keys as sbk

# ── the Build page button ────────────────────────────────────────────────────────

qt = pytest.importorskip("hugmesh_studio.gui.qt",
                         reason="no Qt binding (PySide6/PyQt6) installed")
os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from test_pages_build_sections import (_pinned_host, advance_to, qapp,  # noqa: E402,F401
                                       wiz)


@pytest.fixture
def build(wiz):  # noqa: F811
    from hugmesh_studio.gui.pages import build as build_mod
    page = advance_to(wiz, build_mod.BuildPage)
    return page


def test_the_button_fills_both_fields_and_says_where(build, tmp_path, monkeypatch):
    from hugmesh_studio.gui.pages import build as build_mod
    seen = []

    def fake_make(folder, brand="", runner=None):
        seen.append(folder)
        os.makedirs(folder, exist_ok=True)
        return sbk.MadeKeys(folder=folder, key=os.path.join(folder, "kernel_key.pem"),
                            cert=os.path.join(folder, "kernel_key.der"))
    monkeypatch.setattr(build_mod.secureboot_keys, "make", fake_make)
    build.secureboot_key.setText("")
    build.secureboot_cert.setText("")
    build.secure_boot.setChecked(False)
    build.make_sb_btn.click()
    assert len(seen) == 1
    assert build.secureboot_key.text() == os.path.join(seen[0], "kernel_key.pem")
    assert build.secureboot_cert.text() == os.path.join(seen[0], "kernel_key.der")
    assert build.secure_boot.isChecked(), "made keys are for signing: Secure Boot on"
    note = build.make_sb_note
    assert not note.isHidden() and seen[0] in note.text() and "Keep a copy" in note.text()
    # the button sits inside the Secure Boot section, on screen
    btn = build.make_sb_btn
    assert build.sb_section.isAncestorOf(btn)
    assert btn.width() > 0 and btn.height() > 0


def test_a_filled_field_is_never_replaced(build, monkeypatch):
    from hugmesh_studio.gui.pages import build as build_mod
    monkeypatch.setattr(build_mod.secureboot_keys, "make",
                        lambda *a, **k: pytest.fail("must not make keys"))
    build.secureboot_key.setText("/keys/kernel_key.pem")
    build.make_sb_btn.click()
    assert build.secureboot_key.text() == "/keys/kernel_key.pem"
    assert "already set" in build.make_sb_note.text()


def test_a_refusal_is_shown_in_its_own_words(build, monkeypatch):
    from hugmesh_studio.gui.pages import build as build_mod

    def refuse(*a, **k):
        raise sbk.SecureBootKeyError("openssl is not installed on this computer, so …")
    monkeypatch.setattr(build_mod.secureboot_keys, "make", refuse)
    build.secureboot_key.setText("")
    build.secureboot_cert.setText("")
    build.make_sb_btn.click()
    assert build.secureboot_key.text() == ""
    assert build.make_sb_note.text().startswith("No Secure Boot key was made. openssl")
    assert build.make_sb_btn.isEnabled()
