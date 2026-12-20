"""Go live for a Docker mesh (core/docker_golive.py, the localmesh page's Public line).

Before this, a mesh started on the Docker route had no way to go live and nothing in
the Studio said whether it had. The stack's public door is the Cloudflare tunnel of
``scripts/kind-tunnel.sh`` (``TUNNEL_LANE=stack``); its shell guard is
tests/scripts/test-kind-tunnel.sh. These pin the Studio's side: the status is read
and said in words, the token is stored owner-only and never echoed, the command
carries the operator's statement and the domains, and the page shows it all.
"""
from __future__ import annotations

import os
import stat
import subprocess
import types

import pytest

from hugmesh_studio.core import docker_golive as dg


def _gen(tmp_path):
    (tmp_path / "scripts").mkdir()
    (tmp_path / "scripts" / "kind-tunnel.sh").write_text("#!/bin/sh\n")
    return tmp_path


def _runner(rc, out, seen=None):
    def run(argv, **kw):
        if seen is not None:
            seen.append((argv, kw))
        return types.SimpleNamespace(returncode=rc, stdout=out, stderr="")
    return run


def test_live_state_names_the_public_urls(tmp_path):
    seen = []
    st = dg.read_state(_gen(tmp_path), https_port=8499, runner=_runner(
        0, 'tunnel: running and connected ({"readyConnections":1})\n'
           "domains: shop.example www.shop.example\n", seen))
    assert st.live is True
    assert st.urls == ("https://shop.example", "https://www.shop.example")
    assert st.headline() == ("Public: LIVE through a Cloudflare tunnel at "
                             "https://shop.example, https://www.shop.example.")
    argv, kw = seen[0]
    assert argv == ["bash", "scripts/kind-tunnel.sh", "status"]
    assert kw["env"]["TUNNEL_LANE"] == "stack" and kw["env"]["PUBLIC_HTTPS_PORT"] == "8499"


@pytest.mark.parametrize(("rc", "out", "want"), [
    (1, "tunnel: container hugmesh-stack-cloudflared is not running", "No tunnel is running"),
    (1, "tunnel: running but NOT connected to the edge (ready=503)", "not connected"),
])
def test_not_live_says_why(tmp_path, rc, out, want):
    st = dg.read_state(_gen(tmp_path), runner=_runner(rc, out))
    assert st.live is False and want in st.headline()


def test_a_check_that_cannot_run_is_not_known_never_not_live(tmp_path):
    def boom(argv, **kw):
        raise subprocess.TimeoutExpired(argv, 1)
    assert dg.read_state(_gen(tmp_path), runner=boom).live is None
    assert dg.read_state(tmp_path / "nope").live is None


def test_the_token_is_saved_owner_only_and_never_in_a_message(tmp_path):
    p = dg.save_token(tmp_path, "  eyJhIjoiYiJ9-token  \n")
    assert p == dg.token_path(tmp_path) and p.read_text() == "eyJhIjoiYiJ9-token\n"
    assert stat.S_IMODE(p.stat().st_mode) == 0o600
    assert stat.S_IMODE(p.parent.stat().st_mode) == 0o700
    assert dg.has_token(tmp_path)
    with pytest.raises(ValueError) as e:
        dg.save_token(tmp_path, "two words-secret")
    assert "secret" not in str(e.value)
    assert p.read_text() == "eyJhIjoiYiJ9-token\n", "a refused value replaces nothing"
    assert [f for f in os.listdir(p.parent) if f.startswith(".tunnel-token.")] == []


def test_up_carries_the_domains_and_the_operators_statement(tmp_path):
    argv, env = dg.up_command(tmp_path, ["Shop.Example.", "bad_name", "shop.example", "a.b"],
                              access_confirmed=True, https_port=8488)
    assert argv == ["bash", "scripts/kind-tunnel.sh", "up"]
    assert env["STACK_TUNNEL_DOMAINS"] == "shop.example a.b"
    assert env["STACK_TUNNEL_ACCESS_CONFIRMED"] == "1" and env["TUNNEL_LANE"] == "stack"
    _a, env = dg.up_command(tmp_path, ["shop.example"], access_confirmed=False)
    assert env["STACK_TUNNEL_ACCESS_CONFIRMED"] == "", "no statement: the script refuses"
    assert dg.down_command(tmp_path)[0] == ["bash", "scripts/kind-tunnel.sh", "down"]


# ── the dialog ──────────────────────────────────────────────────────────────────────

@pytest.fixture(scope="session")
def qapp():
    QtWidgets = pytest.importorskip("PySide6.QtWidgets")  # the plain pytest job has no Qt
    return (QtWidgets.QApplication.instance()
            or QtWidgets.QApplication(["hugmesh-studio-docker-golive-tests"]))


def _fake_token(tunnel="0f9a8b7c-1234-4abc-9def-0123456789ab"):
    """A token SHAPED like Cloudflare's (base64 of {a, t, s}); every value is made up."""
    import base64
    import json
    return base64.b64encode(json.dumps(
        {"a": "f" * 32, "t": tunnel, "s": base64.b64encode(b"x" * 32).decode()}).encode()).decode()


def test_check_token_reads_the_tunnel_and_never_the_secret():
    ok, msg = dg.check_token("  " + _fake_token() + "\n")
    assert ok and "0f9a8b7c" in msg and "xxxx" not in msg and "eHh4" not in msg
    for bad in ("", "two words", "not-base64-at-all!!", "eyJhIjoiYiJ9"):
        ok, msg = dg.check_token(bad)
        assert not ok and msg


def test_the_kind_lane_gets_its_own_variables_and_shares_the_one_token(tmp_path):
    argv, env = dg.up_command(tmp_path, ["shop.example"], access_confirmed=True,
                              https_port=8488, lane="kind")
    assert argv == ["bash", "scripts/kind-tunnel.sh", "up"] and env["TUNNEL_LANE"] == "kind"
    assert env["KIND_TUNNEL_DOMAINS"] == "shop.example"
    assert env["KIND_TUNNEL_ACCESS_CONFIRMED"] == "1"
    assert env["KIND_TUNNEL_TOKEN_FILE"] == str(dg.token_path(tmp_path))
    assert "STACK_TUNNEL_DOMAINS" not in env and "PUBLIC_HTTPS_PORT" not in env
    assert dg.down_command(tmp_path, lane="kind")[1]["TUNNEL_LANE"] == "kind"
    seen = []
    dg.read_state(_gen(tmp_path), runner=_runner(0, "", seen), lane="kind")
    assert seen[0][1]["env"]["TUNNEL_LANE"] == "kind"
    with pytest.raises(ValueError):
        dg.up_command(tmp_path, ["a.b"], access_confirmed=True, lane="qemu")


def test_test_token_says_ok_or_why_and_a_bad_token_is_never_saved(qapp, tmp_path):
    from hugmesh_studio.gui.pages._docker_golive_dialog import DockerGoLiveDialog
    dlg = DockerGoLiveDialog(tmp_path, ["shop.example"], is_prod=True, lane="kind")
    assert "8443" in dlg.findChildren(type(dlg.token_note))[0].text()
    dlg.token.setText("not a token")
    dlg.test_btn.click()
    assert not dlg.token_result.isHidden() and "not a tunnel token" in dlg.token_result.text()
    dlg.token.setText("eyJhIjoiYiJ9")
    dlg.statement.setChecked(True)
    dlg.go_btn.click()
    assert dlg.result() != dlg.DialogCode.Accepted and not dg.has_token(tmp_path)
    dlg.token.setText(_fake_token())
    assert dlg.token_result.isHidden(), "a changed token hides the old answer"
    dlg.test_btn.click()
    assert "Token OK" in dlg.token_result.text()
    _shot(dlg, "docker-golive-dialog-tested")
    dlg.go_btn.click()
    assert dlg.result() == dlg.DialogCode.Accepted and dg.has_token(tmp_path)


def test_the_dialog_needs_a_name_a_token_and_the_statement(qapp, tmp_path):
    from hugmesh_studio.gui.pages._docker_golive_dialog import DockerGoLiveDialog
    dlg = DockerGoLiveDialog(tmp_path, ["shop.example", "www.shop.example"], is_prod=True)
    assert list(dlg.domain_boxes) == ["shop.example", "www.shop.example"]
    assert not dlg.go_btn.isEnabled()
    tok = _fake_token()
    dlg.token.setText(tok)
    assert not dlg.go_btn.isEnabled(), "the statement is the operator's to tick"
    dlg.statement.setChecked(True)
    assert dlg.go_btn.isEnabled()
    dlg.domain_boxes["shop.example"].setChecked(False)
    dlg.domain_boxes["www.shop.example"].setChecked(False)
    assert not dlg.go_btn.isEnabled()
    dlg.domain_boxes["www.shop.example"].setChecked(True)
    dlg.go_btn.click()
    assert dlg.result() == dlg.DialogCode.Accepted
    assert dlg.chosen_domains() == ("www.shop.example",)
    assert dg.token_path(tmp_path).read_text() == tok + "\n" and dlg.token.text() == ""
    # a second visit knows a token is saved and does not ask for it again
    again = DockerGoLiveDialog(tmp_path, ["shop.example"], is_prod=True)
    again.statement.setChecked(True)
    assert again.go_btn.isEnabled() and "already saved" in again.token_note.text()
    _shot(dlg, "docker-golive-dialog")


def _shot(widget, name):
    d = os.environ.get("HUGMESH_DOCKER_GOLIVE_SHOT")
    if d:
        widget.resize(560, widget.sizeHint().height())
        widget.grab().save(os.path.join(d, f"{name}.png"))


# ── the localmesh page: the Public line, Go live, Take offline ────────────────────────

@pytest.fixture
def lm_page(qapp, monkeypatch, tmp_path):
    import time as _time
    from types import SimpleNamespace
    from hugmesh_studio.core import local_mesh_bootstrap as lmb
    from hugmesh_studio.gui.pages import localmesh as localmesh_mod
    from test_localmesh_saved_meshes import GENERATOR_DIR, _Stack
    stack = _Stack()
    stack.public_https_port = 8488
    stack.onion_url = lambda: "http://abcdefghij.onion:8080"
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "_stack_node", lambda self: stack)
    monkeypatch.setattr(lmb.LocalMeshBootstrap, "guard_host_local", lambda self: (True, ""))
    p = localmesh_mod.LocalMeshPage(
        SimpleNamespace(generator_dir=GENERATOR_DIR, cfg=SimpleNamespace(),
                        localmesh_selected=True))

    def settle():
        deadline = _time.monotonic() + 8
        while _time.monotonic() < deadline:
            busy = [w for w in (getattr(p, "_public_worker", None),
                                getattr(p, "_tunnel_worker", None)) if w is not None]
            for w in busy:
                w.wait(200)
            qapp.processEvents()
            if not busy:
                break
    p.settle = settle
    yield p
    settle()
    for name in ("_node_probe", "_probe", "_e2e_probe"):
        t = getattr(p, name, None)
        if t is not None:
            t.wait(5000)
    qapp.processEvents()
    p.deleteLater()


def test_a_stopped_mesh_is_not_public_and_cannot_go_live(lm_page):
    lm_page._running = False
    lm_page._on_mesh_state(False, "not started")
    lm_page.settle()
    assert "not live" in lm_page._public_label.text()
    assert not lm_page.go_live_btn.isEnabled() and not lm_page.offline_btn.isVisible()


def test_a_running_live_mesh_names_its_urls_and_onion(lm_page, monkeypatch):
    monkeypatch.setattr(dg, "read_state", lambda *a, **k: dg.LiveState(
        True, "connected", ("shop.example",)))
    lm_page._running = False
    lm_page._on_mesh_state(True, "up")
    lm_page.settle()
    assert lm_page._public_label.text().splitlines() == [
        "Public: LIVE through a Cloudflare tunnel at https://shop.example.",
        "Tor: http://abcdefghij.onion:8080 (open it in Tor Browser)."]
    assert lm_page.go_live_btn.isEnabled() and lm_page.go_live_btn.text() == "Change names…"
    assert not lm_page.offline_btn.isHidden()


def test_go_live_runs_the_stack_tunnel_and_shows_a_refusal_in_its_own_words(
        lm_page, monkeypatch, tmp_path):
    from hugmesh_studio.gui.pages import localmesh as localmesh_mod
    monkeypatch.setattr(dg, "read_state", lambda *a, **k: dg.LiveState(False, "No tunnel."))
    lm_page._running = False
    lm_page._on_mesh_state(True, "up")
    lm_page.settle()
    assert lm_page.go_live_btn.isEnabled()

    class _Dlg:
        DialogCode = localmesh_mod.QtWidgets.QDialog.DialogCode
        statement = types.SimpleNamespace(isChecked=lambda: True)

        def __init__(self, gen, domains, *, is_prod, parent=None, **kw):
            _Dlg.offered = domains
            _Dlg.kw = kw

        def exec(self):
            return self.DialogCode.Accepted

        def chosen_domains(self):
            return ("shop.example",)
    monkeypatch.setattr(localmesh_mod, "DockerGoLiveDialog", _Dlg)
    ran = []

    class _Worker(localmesh_mod.QtCore.QObject):
        done = localmesh_mod.Signal(int, str)

        def __init__(self, gen, argv, env, parent=None):
            super().__init__(parent)
            ran.append((argv, env))

        def start(self):
            self.done.emit(1, "==> local door answers 200 for shop.example\n"
                              "stack-tunnel: a Casdoor on this mesh still accepts the factory "
                              "admin login ... Run 'make stack-seed'")

        def wait(self, *_a):
            return True
    monkeypatch.setattr(localmesh_mod, "TunnelWorker", _Worker)
    lm_page.go_live_btn.click()
    argv, env = ran[0]
    assert argv == ["bash", "scripts/kind-tunnel.sh", "up"]
    assert env["STACK_TUNNEL_DOMAINS"] == "shop.example"
    assert env["STACK_TUNNEL_ACCESS_CONFIRMED"] == "1" and env["PUBLIC_HTTPS_PORT"] == "8488"
    text = lm_page._public_label.text()
    assert "not changed" in text and "make stack-seed" in text


def test_go_live_publishes_the_kind_lane_when_only_it_runs(lm_page, monkeypatch):
    """On the DevOps lane the Docker mesh is down: Go live used to stay grey there."""
    from hugmesh_studio.gui.pages import localmesh as localmesh_mod
    seen_lanes = []
    monkeypatch.setattr(dg, "read_state", lambda *a, **k: (
        seen_lanes.append(k.get("lane")) or dg.LiveState(False, "No tunnel.")))
    lm_page._running = False
    lm_page._on_mesh_state(False, "not started")
    lm_page.settle()
    assert not lm_page.go_live_btn.isEnabled()
    # the monitor's kind answer, pinned (a real monitor probe may land during settle)
    monkeypatch.setattr(lm_page, "_kind_lane_running", lambda: True)
    assert lm_page._tunnel_lane() == "kind"
    lm_page._probe_public()
    lm_page.settle()
    assert lm_page.go_live_btn.isEnabled() and seen_lanes[-1] == "kind"

    class _Dlg:
        DialogCode = localmesh_mod.QtWidgets.QDialog.DialogCode
        statement = types.SimpleNamespace(isChecked=lambda: True)

        def __init__(self, gen, domains, *, is_prod, parent=None, **kw):
            _Dlg.kw = kw

        def exec(self):
            return self.DialogCode.Accepted

        def chosen_domains(self):
            return ("shop.example",)
    monkeypatch.setattr(localmesh_mod, "DockerGoLiveDialog", _Dlg)
    ran = []

    class _Worker(localmesh_mod.QtCore.QObject):
        done = localmesh_mod.Signal(int, str)

        def __init__(self, gen, argv, env, parent=None):
            super().__init__(parent)
            ran.append((argv, env))

        def start(self):
            self.done.emit(0, "")

        def wait(self, *_a):
            return True
    monkeypatch.setattr(localmesh_mod, "TunnelWorker", _Worker)
    lm_page.go_live_btn.click()
    assert _Dlg.kw.get("lane") == "kind"
    argv, env = ran[0]
    assert env["TUNNEL_LANE"] == "kind" and env["KIND_TUNNEL_DOMAINS"] == "shop.example"


def test_the_github_export_has_its_own_button_beside_go_live(lm_page, monkeypatch):
    """Operator 2026-12-20: the GitHub config is separate from going live."""
    from hugmesh_studio.gui.pages import golive as golive_mod
    opened = []
    monkeypatch.setattr(golive_mod, "open_org_export",
                        lambda gen, current=None: opened.append(gen) or "wiz")
    assert lm_page.org_export_btn.text() == "Export to GitHub org…"
    lm_page.org_export_btn.click()
    assert opened == [lm_page.generator_dir] and lm_page._org_export_wiz == "wiz"
    # beside Go live, not inside it, and on screen at the page's width
    assert lm_page.org_export_btn.parentWidget() is lm_page.go_live_btn.parentWidget()
    d = os.environ.get("HUGMESH_DOCKER_GOLIVE_SHOT")
    if d:
        lm_page.resize(1000, 900)
        lm_page.go_live_btn.parentWidget().grab().save(os.path.join(d, "localmesh-public-rows.png"))
