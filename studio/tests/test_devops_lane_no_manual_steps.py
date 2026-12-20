"""Starting the DevOps (kind) lane from the Studio must leave nothing for a person to do
(operator report 2026-12-20: "if this was needed it should have been automatic").

Three gaps, each pinned here:
  * the lane never built or loaded the mesh's own images, so 28 first-party pods sat in
    ImagePullBackOff until `make kind-images` was typed;
  * it never wrote the mesh's domains to tests/stack/.looks (only the Docker start did),
    and with the Studio's sample domains off the look door had nothing to serve;
  * the mesh's own domain reached neither the door nor bootstrap-kind.sh's KIND_DOMAIN,
    so a mesh set up as snapdragon.systems came up as plain hugmesh.net.
No make, docker or cluster runs: _make and the preflights are stubbed."""
from __future__ import annotations

import json
import os
import threading

from hugmesh_studio.core import look_serving
from hugmesh_studio.core.local_stack_node import LocalStackNode

LOOK = {"primary": "#123456", "header_text": "Snapdragon"}


def _node(tmp_path, monkeypatch, *, domain="", brands=(), calls=None, fail=(), cancel_after=None):
    (tmp_path / ".git").mkdir(exist_ok=True)
    monkeypatch.setattr(LocalStackNode, "devops_available", lambda self: [])
    monkeypatch.setattr(LocalStackNode, "devops_repo_access", lambda self: [])
    monkeypatch.setenv("ARGOCD_REPO_TOKEN", "x")   # skip the mode probe
    calls = [] if calls is None else calls

    def _make(self, target, timeout, extra_env=None, on_line=None, cancel=None):
        calls.append((target, dict(extra_env or {})))
        if cancel_after == target and cancel is not None:
            cancel.set()
        return (target not in fail), f"{target} out"
    monkeypatch.setattr(LocalStackNode, "_make", _make)
    node = LocalStackNode(str(tmp_path), domain=domain, superbrand_look=LOOK,
                          look_brands=look_serving.served_brands(list(brands), domain))
    return node, calls


def _domains(tmp_path):
    p = tmp_path / "tests" / "stack" / ".looks" / "domains.json"
    return [r["name"] for r in json.loads(p.read_text())["domains"]] if p.exists() else None


def test_images_are_built_and_loaded_after_kind_up(tmp_path, monkeypatch):
    node, calls = _node(tmp_path, monkeypatch)
    lines: list[str] = []
    ok, _ = node.devops_up(on_line=lines.append)
    assert ok is True
    assert [c[0] for c in calls] == ["kind-up", "kind-images"]
    assert any("make kind-images" in ln for ln in lines)


def test_no_image_build_when_kind_up_failed_or_was_cancelled(tmp_path, monkeypatch):
    node, calls = _node(tmp_path, monkeypatch, fail=("kind-up",))
    ok, _ = node.devops_up(on_line=lambda s: None)
    assert ok is False and [c[0] for c in calls] == ["kind-up"]
    node, calls = _node(tmp_path, monkeypatch, cancel_after="kind-up")
    node.devops_up(on_line=lambda s: None, cancel=threading.Event())
    assert [c[0] for c in calls] == ["kind-up"]


def test_a_failed_image_load_fails_the_start(tmp_path, monkeypatch):
    node, _ = _node(tmp_path, monkeypatch, fail=("kind-images",))
    ok, msg = node.devops_up(on_line=lambda s: None)
    assert ok is False and "kind-images out" in msg


def test_the_meshs_own_domain_and_its_look_reach_the_kind_door(tmp_path, monkeypatch):
    node, calls = _node(tmp_path, monkeypatch, domain="snapdragon.systems",
                        brands=[{"name": "shop.example.org", "look": {"primary": "#aa0000"}}])
    node.devops_up(on_line=lambda s: None)
    assert _domains(tmp_path) == ["shop.example.org", "snapdragon.systems"]
    css = tmp_path / "tests" / "stack" / ".looks" / "by-host" / "snapdragon.systems" / "hug-theme.css"
    assert css.exists() and "#123456" in css.read_text()
    assert calls[0][1].get("KIND_DOMAIN") == "snapdragon.systems"


def test_test_mode_adds_no_domain_and_no_kind_domain(tmp_path, monkeypatch):
    node, calls = _node(tmp_path, monkeypatch, domain="")
    node.devops_up(on_line=lambda s: None)
    assert "KIND_DOMAIN" not in calls[0][1]
    assert _domains(tmp_path) is None          # nothing recorded: the door is skipped, not failed


def test_with_own_domain_rules():
    own = look_serving.with_own_domain
    b = look_serving.served_brands([{"name": "a.example.org"}])
    assert [x.name for x in own(b, "Snapdragon.Systems", LOOK)] == ["a.example.org", "snapdragon.systems"]
    assert [x.name for x in own(b, "hugmesh.net", LOOK)] == ["a.example.org"]
    assert [x.name for x in own(b, "", LOOK)] == ["a.example.org"]
    assert [x.name for x in own(b, "not a name", LOOK)] == ["a.example.org"]
    assert [x.name for x in own(b, "a.example.org", LOOK)] == ["a.example.org"]
    clash = look_serving.served_brands([{"name": "x.example.org", "id": "snapdragon-systems"}])
    added = own(clash, "snapdragon.systems", LOOK)[-1]
    assert added.bid != "snapdragon-systems" and added.has_own_look


def test_the_docker_start_still_serves_only_the_added_domains(tmp_path, monkeypatch):
    """The Docker lane's own name keeps its look from HUG_THEME_CSS: start() must not add it."""
    node, _ = _node(tmp_path, monkeypatch, domain="snapdragon.systems",
                    brands=[{"name": "shop.example.org", "look": {"primary": "#aa0000"}}])
    node._write_looks()
    assert _domains(tmp_path) == ["shop.example.org"]
