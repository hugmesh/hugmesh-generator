"""The Go-Live wizard's actions that did nothing, or did the wrong thing (2026-12-14).

The operator: "a lot of the golive preview and generate and other options dont work".
A walk of every step on a computer that is not a HugMesh node found:

* Generate with a token, run as a normal user: the driver could not write
  /etc/hugmesh/keys, only WARNED, and the plan ended "exited 0" with the token dropped;
* Rollback stayed pressable where commit is refused (this host is not a node), so it
  opened a terminal to delete a marker nothing enforces;
* "Open artifacts folder" before the first Generate opened nothing and said nothing;
* the Verify step checked nothing: its only button re-read the posture.
"""
from __future__ import annotations

import os
import socket
import stat
from types import SimpleNamespace

import pytest

from hugmesh_studio.core import golive_driver as gd_mod
from hugmesh_studio.core import golive_target
from hugmesh_studio.core.golive_driver import GoLiveDriver, GoLiveOptions

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


@pytest.fixture
def state(tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))
    monkeypatch.setenv("GL_ETC_HUGMESH", str(tmp_path / "etc-hugmesh"))
    monkeypatch.setattr(golive_target, "local_node_refusal",
                        lambda *a, **k: "this host is not a HugMesh node")
    return tmp_path


def test_a_plan_off_a_node_keeps_the_token_in_a_private_studio_folder(state):
    d = GoLiveDriver(ROOT, is_root=False)
    want = os.path.join(str(state / "state"), "go-live-keys")
    assert d.default_keys_dir == want
    o = GoLiveOptions(provider="cloudflare-tunnel", domain="walkmesh.net",
                      out_dir=str(state / "out"), token_file=str(state / "tok"))
    argv = d.command("plan", o)
    assert argv[argv.index("--keys-dir") + 1] == want
    assert "--keys-dir" not in d.command("status", o)
    # no token handed over: nothing is stored, the argv is as before
    assert "--keys-dir" not in d.command("plan", GoLiveOptions(provider="byo-domain"))
    # a folder the person named wins
    o2 = GoLiveOptions(provider="cloudflare-tunnel", domain="walkmesh.net",
                       keys_dir=str(state / "mine"), token_file=str(state / "tok"))
    argv = d.command("plan", o2)
    assert argv[argv.index("--keys-dir") + 1] == str(state / "mine")


def test_on_a_node_as_root_the_drivers_own_folder_stays(monkeypatch, tmp_path):
    monkeypatch.setattr(golive_target, "local_node_refusal", lambda *a, **k: "")
    d = GoLiveDriver(ROOT, is_root=True)
    assert d.default_keys_dir == ""
    assert "--keys-dir" not in d.command("plan", GoLiveOptions(provider="byo-domain",
                                                               token_file="/t"))


def test_the_token_really_lands_and_the_folder_is_private(state):
    d = GoLiveDriver(ROOT, is_root=False)
    tok = state / "tok"
    tok.write_text("walk-token-0123456789")
    os.chmod(tok, 0o600)
    lines: list[str] = []
    code = d.run("plan", GoLiveOptions(provider="cloudflare-tunnel", domain="walkmesh.net",
                                       out_dir=str(state / "out"), token_file=str(tok)),
                 on_line=lines.append)
    text = "\n".join(lines)
    assert code == 0, text
    assert "could not store token" not in text
    keys = d.default_keys_dir
    assert stat.S_IMODE(os.stat(keys).st_mode) == 0o700
    stored = os.path.join(keys, "cloudflared", "tunnel-token")
    assert open(stored).read().strip() == "walk-token-0123456789"


def test_an_unwritable_keys_folder_is_said_before_the_run(state):
    locked = state / "locked"
    locked.mkdir()
    os.chmod(locked, 0o500)
    try:
        if os.access(locked, os.W_OK):
            pytest.skip("running as root: every folder is writable")
        d = GoLiveDriver(ROOT, is_root=False)
        o = GoLiveOptions(provider="cloudflare-tunnel", domain="walkmesh.net",
                          keys_dir=str(locked / "keys"))
        why = d.keys_dir_problem(o, has_secret=True)
        assert "cannot write" in why
        assert any("cannot write" in p for p in d.preflight(o, has_secret=True))
        # no token, nothing stored: nothing to say
        assert d.keys_dir_problem(o, has_secret=False) == ""
    finally:
        os.chmod(locked, 0o700)


# ── the Verify step checks the edge ──────────────────────────────────────────────
def test_the_edge_check_reports_each_name_and_the_https_answer():
    from hugmesh_studio.core import golive_verify
    seen = []

    def resolve(host):
        seen.append(host)
        if host.startswith("api."):
            raise socket.gaierror("Name or service not known")
        return ["203.0.113.7"]
    checks = golive_verify.check_edge("WalkMesh.net.", resolve=resolve, head=lambda u: 200)
    assert seen == ["walkmesh.net", "api.walkmesh.net"]
    assert [c.ok for c in checks] == [True, False, True]
    lines = golive_verify.check_lines(checks)
    assert lines[0].startswith("OK") and "203.0.113.7" in lines[0]
    assert lines[1].startswith("NOT OK") and "does not resolve" in lines[1]
    assert "status 200" in lines[2]
    assert not any("All passed" in x for x in lines)


def test_an_edge_that_answers_5xx_or_not_at_all_is_not_ok():
    from hugmesh_studio.core import golive_verify
    ok = lambda h: ["198.51.100.1"]  # noqa: E731
    c = golive_verify.check_edge("walkmesh.net", resolve=ok, head=lambda u: 502)
    assert c[-1].ok is False and "not answering" in c[-1].line

    def refused(u):
        raise ConnectionRefusedError("connection refused")
    c = golive_verify.check_edge("walkmesh.net", resolve=ok, head=refused)
    assert c[-1].ok is False and "did not answer" in c[-1].line
    all_ok = golive_verify.check_edge("walkmesh.net", resolve=ok, head=lambda u: 401)
    assert "All passed" in golive_verify.check_lines(all_ok)[-1]
    assert golive_verify.check_edge("")[0].ok is False


# ── the window ──────────────────────────────────────────────────────────────────
def _wizard(qtbot_app, state):
    from hugmesh_studio.gui.pages import golive as gl
    return gl, gl.GoLiveWizard(ROOT, work_dir=str(state / "work"))


@pytest.fixture
def qapp():
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")
    from hugmesh_studio.gui.qt import QtWidgets
    return QtWidgets.QApplication.instance() or QtWidgets.QApplication([])


def test_rollback_is_greyed_where_no_commit_can_run(qapp, state):
    gl, w = _wizard(qapp, state)
    w.opts.provider, w.opts.domain = "byo-domain", "walkmesh.net"
    flip = next(p for p in w._pages if isinstance(p, gl.GoLiveFlipPage))
    flip.initializePage()
    assert not flip.rollback_btn.isEnabled()
    assert "not a HugMesh node" in flip.rollback_btn.toolTip()
    calls = []
    w.driver.run_rollback_in_terminal = lambda **k: calls.append(k) or (True, "")
    flip._rollback()
    assert calls == [] and "not a HugMesh node" in flip.out.text()


def test_open_artifacts_before_generate_says_why(qapp, state, monkeypatch):
    gl, w = _wizard(qapp, state)
    w.opts.provider, w.opts.domain = "byo-domain", "walkmesh.net"
    w.opts.out_dir = str(state / "not-yet")
    page = next(p for p in w._pages if isinstance(p, gl.GoLiveGeneratePage))
    opened = []
    monkeypatch.setattr(gl.QtGui.QDesktopServices, "openUrl",
                        staticmethod(lambda u: opened.append(u) or True))
    page._open_folder()
    assert opened == []
    assert "No artifacts yet" in page.log.toPlainText()


def test_generate_refuses_a_token_it_could_not_store(qapp, state, monkeypatch):
    gl, w = _wizard(qapp, state)
    w.opts.provider, w.opts.domain = "cloudflare-tunnel", "walkmesh.net"
    w.token_secret = "walk-token-0123456789"
    monkeypatch.setattr(w.driver, "keys_dir_problem",
                        lambda o, has_secret=False: "The token would be stored in X, "
                                                    "which this user cannot write")
    page = next(p for p in w._pages if isinstance(p, gl.GoLiveGeneratePage))
    started = []
    monkeypatch.setattr(gl, "_DriverWorker", lambda *a: started.append(a))
    page._generate()
    assert started == []
    assert "Not generated" in page.log.toPlainText()


def test_verify_has_a_check_that_runs(qapp, state, monkeypatch):
    from hugmesh_studio.core import golive_verify
    gl, w = _wizard(qapp, state)
    w.opts.provider, w.opts.domain = "byo-domain", "walkmesh.net"
    monkeypatch.setattr(golive_verify, "check_edge",
                        lambda d: [golive_verify.Check(True, f"{d} resolves to 192.0.2.1.")])
    page = next(p for p in w._pages if isinstance(p, gl.GoLiveVerifyPage))
    page.initializePage()
    page.check_btn.click()
    page.wait()
    for _ in range(20):
        qapp.processEvents()
    assert "walkmesh.net resolves to 192.0.2.1." in page.edge.toPlainText()
    assert page.check_btn.isEnabled()
