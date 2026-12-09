"""A mesh node that joins over Tor, and a start that reports whether it joined.

1. An onion login server (http://<x>.onion:8080, the headscale door of a
   HEADSCALE=1 TOR=1 mesh) gets a Tor client beside the node: the overlay is written,
   passed to compose, and points tailscale's proxy at it. Any other login server
   leaves no overlay, and a later ordinary start removes a stale one.
2. `up -d` succeeding is not a join: start() waits for BackendState Running and
   reports a node that never gets there as a failure, with a hint.
3. A key that is not a Tailscale key, with no login server, is refused before
   anything runs (tailscale would take it to Tailscale's own service).
"""
import json
import os
import subprocess

import pytest

from hugmesh_studio.core import mesh_node, resource_limits as rl
from hugmesh_studio.core.local_mesh import LocalMeshConfig, LocalMeshNode

STUDIO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GENERATOR_DIR = os.path.dirname(STUDIO_ROOT)
ONION = "jhbnhua6kdvln3elglvmwjddbhqeobiunswe4xzu5xij2dlb2fwx6fad.onion"


def _status(state, name="laptop.hugmesh.net."):
    return json.dumps({"BackendState": state, "Self": {"DNSName": name}})


@pytest.fixture
def compose(monkeypatch, tmp_path):
    """Record compose calls; answer `tailscale status --json` from `replies`."""
    calls = []
    replies = []
    logs = {"text": ""}

    def fake_run(argv, **kw):
        calls.append(list(argv))
        if "exec" in argv:
            rc, out = replies.pop(0) if len(replies) > 1 else replies[0]
            return subprocess.CompletedProcess(argv, rc, out, "")
        if "logs" in argv:
            return subprocess.CompletedProcess(argv, 0, logs["text"], "")
        return subprocess.CompletedProcess(argv, 0, "", "")

    monkeypatch.setattr(mesh_node, "_compose_base", lambda: ["docker", "compose"])
    monkeypatch.setattr(mesh_node.subprocess, "run", fake_run)
    monkeypatch.setattr(mesh_node.time, "sleep", lambda s: None)
    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path / "xdg"))
    for k in (rl.CPUS_ENV, rl.MEMORY_ENV, rl.GPUS_ENV, "TS_AUTHKEY", "TS_EXTRA_ARGS"):
        monkeypatch.delenv(k, raising=False)
    return calls, replies, logs


def _node(tmp_path, login="", key="0123456789abcdef0123456789abcdef0123456789abcdef"):
    cfg = LocalMeshConfig(auth_key=key, node_name="laptop", login_server=login,
                          workdir=str(tmp_path / "wd"))
    return LocalMeshNode(GENERATOR_DIR, cfg)


def _up(calls):
    return [c for c in calls if "up" in c]


# ── 1. the Tor client ────────────────────────────────────────────────────────────
def test_an_onion_login_server_gets_a_tor_client_beside_the_node(compose, tmp_path):
    calls, replies, _ = compose
    replies.append((0, _status("Running")))
    node = _node(tmp_path, login=f"http://{ONION}:8080")
    ok, why = node.start()
    assert ok, why
    ov = os.path.join(node.workdir, mesh_node.TOR_OVERLAY)
    up = _up(calls)
    assert len(up) == 1 and ov in up[0], up
    body = open(ov, encoding="utf-8").read()
    assert "HTTPS_PROXY: socks5://tor:9050" in body and "HTTP_PROXY: socks5://tor:9050" in body
    assert "depends_on: [tor]" in body and 'profiles: ["mesh"]' in body
    assert "ports" not in body                       # never a proxy on the host
    df = open(os.path.join(node.workdir, mesh_node.TOR_BUILD_DIR, "Dockerfile"),
              encoding="utf-8").read()
    assert "SocksPolicy reject *" in df and "USER tor" in df
    # the build context holds the Dockerfile only: the .env with the key stays out
    assert os.listdir(os.path.join(node.workdir, mesh_node.TOR_BUILD_DIR)) == ["Dockerfile"]


def test_an_ordinary_login_server_gets_no_tor_and_a_stale_overlay_goes(compose, tmp_path):
    calls, replies, _ = compose
    replies.append((0, _status("Running")))
    assert _node(tmp_path, login=f"http://{ONION}:8080").start()[0]
    calls.clear()
    node = _node(tmp_path, login="https://hs.example.org")
    assert node.start()[0]
    assert not os.path.exists(os.path.join(node.workdir, mesh_node.TOR_OVERLAY))
    assert not os.path.exists(os.path.join(node.workdir, mesh_node.TOR_BUILD_DIR))
    assert not any(mesh_node.TOR_OVERLAY in " ".join(c) for c in calls)


def test_the_login_server_is_read_from_env_before_the_staged_dotenv(compose, tmp_path, monkeypatch):
    node = _node(tmp_path, login="https://hs.example.org")
    node._stage()
    assert node._login_server() == "https://hs.example.org"
    monkeypatch.setenv("TS_EXTRA_ARGS", f"--accept-routes --login-server http://{ONION}:8080")
    assert node._login_server() == f"http://{ONION}:8080"   # compose prefers the env


@pytest.mark.parametrize("url,onion", [
    (f"http://{ONION}:8080", True), (f"http://{ONION}/", True),
    ("https://hs.example.org", False), ("https://onion.example.org", False),
    ("https://example.onion.example.org", False), ("", False)])
def test_is_onion_url(url, onion):
    assert mesh_node.is_onion_url(url) is onion


# ── 2. the join check ────────────────────────────────────────────────────────────
def test_start_reports_the_join(compose, tmp_path):
    calls, replies, _ = compose
    replies += [(1, ""), (0, _status("Starting")), (0, _status("Running"))]
    ok, why = _node(tmp_path, login="https://hs.example.org").start()
    assert ok and "Joined the tailnet as laptop.hugmesh.net" in why
    assert sum(1 for c in calls if "exec" in c) == 3


def test_a_node_that_never_joins_is_a_failure_with_a_hint(compose, tmp_path):
    calls, replies, logs = compose
    replies.append((0, _status("NeedsLogin")))
    logs["text"] = ("tailscale-1 | control: register request: http 500: 500 Internal Server Error\n")
    node = _node(tmp_path, login="https://hs.example.org")
    node.join_wait_s = 0
    ok, why = node.start()
    assert not ok
    assert "has not joined" in why and "NeedsLogin" in why
    assert "Cloudflare" in why and "500 Internal Server Error" in why
    assert "Stop removes it" in why


def test_an_unreachable_onion_says_so(compose, tmp_path):
    _, replies, logs = compose
    replies.append((0, _status("NoState")))
    logs["text"] = f'failed to resolve "{ONION}": no such host\n'
    node = _node(tmp_path, login=f"http://{ONION}:8080")
    node.join_wait_s = 0
    ok, why = node.start()
    assert not ok and "cannot reach the onion" in why


def test_a_non_443_port_is_named_in_the_hint():
    assert "port 8488" in mesh_node.join_hint("https://hs.example.org:8488", "")
    assert "port" not in mesh_node.join_hint(f"http://{ONION}:8080", "")


def test_a_reply_that_is_not_tailscales_is_not_waited_on(compose, tmp_path):
    calls, replies, _ = compose
    replies.append((0, "not json"))
    node = _node(tmp_path, login="https://hs.example.org")
    assert node.start()[0]
    assert sum(1 for c in calls if "exec" in c) == 1


def test_a_failed_up_is_not_followed_by_a_join_wait(compose, tmp_path, monkeypatch):
    calls, _, _ = compose

    def fail_up(argv, **kw):
        calls.append(list(argv))
        return subprocess.CompletedProcess(argv, 1, "", "boom")

    monkeypatch.setattr(mesh_node.subprocess, "run", fail_up)
    ok, why = _node(tmp_path, login="https://hs.example.org").start()
    assert not ok and why == "boom"
    assert not any("exec" in c for c in calls)


# ── 3. the key/login-server check ────────────────────────────────────────────────
def test_a_headscale_key_without_a_login_server_is_refused(compose, tmp_path):
    calls, _, _ = compose
    ok, why = _node(tmp_path, login="").start()
    assert not ok and "login server" in why and "tskey-" in why
    assert not _up(calls)


def test_a_tailscale_key_needs_no_login_server(compose, tmp_path):
    _, replies, _ = compose
    replies.append((0, _status("Running")))
    assert _node(tmp_path, login="", key="tskey-auth-abc123").start()[0]
