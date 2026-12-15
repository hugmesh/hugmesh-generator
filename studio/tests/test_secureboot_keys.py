""""Make Secure Boot keys" on the Build page (the operator's ask, 2026-12-14).

The builder makes a throwaway org key when given none, so every build signed with a
different key. The button makes one key + cert, once, where the operator keeps it
(core/secureboot_keys.py), and fills --secureboot-key / --secureboot-cert.
"""
import os
import shutil
import stat
import subprocess
import types

import pytest

from hugmesh_studio.core import secureboot_keys as sbk

needs_openssl = pytest.mark.skipif(shutil.which("openssl") is None,
                                   reason="no openssl on this host")


@needs_openssl
def test_make_writes_an_owner_only_key_and_a_der_cert(tmp_path):
    folder = str(tmp_path / "sb" / "one")
    made = sbk.make(folder, "Shop")
    assert made.key == os.path.join(folder, "kernel_key.pem")
    assert made.cert == os.path.join(folder, "kernel_key.der")
    assert stat.S_IMODE(os.stat(made.key).st_mode) == 0o600
    assert stat.S_IMODE(os.stat(folder).st_mode) == 0o700
    with open(made.key) as f:
        assert "PRIVATE KEY" in f.read()
    out = subprocess.run(["openssl", "x509", "-inform", "DER", "-in", made.cert,
                          "-noout", "-subject", "-enddate"],
                         capture_output=True, text=True, check=True).stdout
    assert "HugMesh Systems" in out and "HugMesh Secure Boot Shop" in out
    bits = subprocess.run(["openssl", "rsa", "-in", made.key, "-noout", "-text"],
                          capture_output=True, text=True, check=True).stdout
    assert "4096 bit" in bits.splitlines()[0]


@needs_openssl
def test_an_existing_key_is_never_overwritten(tmp_path):
    folder = str(tmp_path / "sb")
    made = sbk.make(folder)
    before = open(made.key).read()
    with pytest.raises(sbk.SecureBootKeyError, match="already holds"):
        sbk.make(folder)
    assert open(made.key).read() == before


def test_a_failed_openssl_leaves_no_half_made_files(tmp_path):
    def runner(argv, **kw):
        # openssl writes a key, then fails: nothing must be left behind
        out = argv[argv.index("-keyout") + 1]
        open(out, "w").write("partial")
        return types.SimpleNamespace(returncode=1, stdout="", stderr="bad subject\n")
    folder = str(tmp_path / "sb")
    with pytest.raises(sbk.SecureBootKeyError, match="bad subject"):
        sbk.make(folder, runner=runner)
    assert os.listdir(folder) == []


def test_missing_openssl_says_so(tmp_path, monkeypatch):
    monkeypatch.setattr(sbk.shutil, "which", lambda _n: None)
    with pytest.raises(sbk.SecureBootKeyError, match="openssl is not installed"):
        sbk.make(str(tmp_path / "sb"))
    assert not (tmp_path / "sb").exists()


def test_the_subject_keeps_only_plain_brand_characters():
    assert sbk._subject("Shop/O=evil") == "/O=HugMesh Systems/CN=HugMesh Secure Boot ShopOevil/"
    assert sbk._subject("") == "/O=HugMesh Systems/CN=HugMesh Secure Boot/"


def test_each_press_gets_its_own_folder_under_the_state_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path))
    a = sbk.default_folder(0)
    b = sbk.default_folder(3600)
    assert a != b and os.path.dirname(a) == os.path.join(str(tmp_path), "secureboot")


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
