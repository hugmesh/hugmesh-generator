"""The prod overlay step's "Get a key" (the operator's ask, 2026-12-14).

A tailnet auth key cannot be made up: it has to come from the control server. So
"Get a key" (and Next, once, with the field empty, without waiting) asks the headscale
running in Docker on this computer for a single-use key, and with none running says
where a key comes from. The key is shown again on the last step beside the Public line, hidden
until Show is ticked. Uses the localmesh page fixture of test_docker_golive.
"""
from __future__ import annotations

import pytest

# The Qt half; the Qt-free mint test is tests/test_overlay_key.py, so it still runs in
# the job that installs no Qt binding (hugmesh-generator#537).
qt = pytest.importorskip("hugmesh_studio.gui.qt",
                         reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio.core import mesh_token  # noqa: E402
from hugmesh_studio.gui.pages import localmesh as localmesh_mod  # noqa: E402

from test_docker_golive import lm_page, qapp  # noqa: E402,F401  (fixtures)

KEY = "hskey-auth-0123456789abcdef0123456789abcdef"


def _wait_key(page, qapp):  # noqa: F811
    for _ in range(100):
        w = page._key_worker
        if w is None:
            break
        w.wait(100)
        qapp.processEvents()
    qapp.processEvents()


@pytest.fixture
def prod(lm_page):  # noqa: F811
    lm_page.env_prod.setChecked(True)
    lm_page.hs_other.setChecked(True)   # another tailnet: the key path these tests cover
    lm_page.boot_auth_key.setText("")
    return lm_page


def test_get_a_key_fills_the_field_from_the_local_headscale(prod, qapp, monkeypatch):  # noqa: F811
    monkeypatch.setattr(localmesh_mod, "_mint_overlay_key",
                        lambda runner=None: (KEY, "hugmesh-headscale"))
    prod.get_key_btn.click()
    _wait_key(prod, qapp)
    assert prod.boot_auth_key.text() == KEY
    note = prod.key_note.text()
    assert "hugmesh-headscale" in note and "single-use" in note and KEY not in note
    assert prod.boot_auth_key.echoMode() == prod.boot_auth_key.EchoMode.Password
    prod.show_key.setChecked(True)
    assert prod.boot_auth_key.echoMode() == prod.boot_auth_key.EchoMode.Normal
    # shown again on the last step, hidden until Show is ticked
    assert not prod.key_line.isHidden() and KEY not in prod.key_line.text()
    prod.show_key_last.setChecked(True)
    assert prod.key_line.text() == f"Tailnet auth key: {KEY}"
    assert KEY not in prod.plan_view.toPlainText(), "the plan never carries the key"


def test_with_no_headscale_it_says_where_a_key_comes_from(prod, qapp, monkeypatch):  # noqa: F811
    def none(runner=None):
        raise mesh_token.TokenError("tool", "No running headscale container was found (…)")
    monkeypatch.setattr(localmesh_mod, "_mint_overlay_key", none)
    prod.get_key_btn.click()
    _wait_key(prod, qapp)
    assert prod.boot_auth_key.text() == ""
    assert prod.key_note.text() == localmesh_mod.NO_HEADSCALE_NOTE
    assert "admin page" in prod.key_note.text()


def test_next_with_an_empty_key_tries_once_and_moves_on(prod, qapp, monkeypatch):  # noqa: F811
    calls = []

    def none(runner=None):
        calls.append(1)
        raise mesh_token.TokenError("tool", "No running headscale container was found")
    monkeypatch.setattr(localmesh_mod, "_mint_overlay_key", none)
    assert prod.overlay_key_on_next() is True, "Next never waits on docker"
    _wait_key(prod, qapp)
    assert calls == [1] and "admin page" in prod.key_note.text()
    # the last step says there is none, and where one comes from
    assert not prod.key_line.isHidden()
    assert prod.key_line.text().startswith("Tailnet auth key: none.")
    assert "admin page" in prod.key_line.text()
    assert prod.overlay_key_on_next() is True
    assert calls == [1], "never a second try, never a made-up key"
    assert prod.boot_auth_key.text() == ""


def test_next_fills_the_key_when_a_headscale_answers(prod, qapp, monkeypatch):  # noqa: F811
    monkeypatch.setattr(localmesh_mod, "_mint_overlay_key",
                        lambda runner=None: (KEY, "hugmesh-headscale"))
    assert prod.overlay_key_on_next() is True
    _wait_key(prod, qapp)
    assert prod.boot_auth_key.text() == KEY
    assert KEY not in prod.key_line.text(), "hidden until Show is ticked"


def test_a_typed_key_or_a_test_mesh_is_left_alone(lm_page, monkeypatch):  # noqa: F811
    monkeypatch.setattr(localmesh_mod, "_mint_overlay_key",
                        lambda runner=None: pytest.fail("must not mint"))
    lm_page.env_prod.setChecked(False)
    assert lm_page.overlay_key_on_next() is True
    lm_page.env_prod.setChecked(True)
    lm_page.boot_auth_key.setText("tskey-typed-by-the-operator")
    assert lm_page.overlay_key_on_next() is True
