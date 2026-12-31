"""Google/Discord app credentials live in Vault only (hugmesh-generator#1107).

Nothing here talks to a real Vault: ``vaults.put_entry/get_entry/vault_route`` are replaced by a
dict. The point is WHERE a secret goes (Vault, never a file, never the saved mesh, never a
preview) and what happens when Vault is down (a refusal that says why, no fallback).
"""
from __future__ import annotations

import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from hugmesh_studio.core import oauth_clients as oc                      # noqa: E402
from hugmesh_studio.core import vaults                                    # noqa: E402
from hugmesh_studio.core.local_mesh_bootstrap import (                    # noqa: E402
    LocalMeshBootstrap, LocalMeshBootstrapConfig)

SECRET = "s3cr3t-VALUE-0123456789"


@pytest.fixture
def vault(monkeypatch, tmp_path):
    store, state = {}, {"up": True}
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    monkeypatch.setenv("HOME", str(tmp_path))
    down = vaults.Capability(False, detail="the kind lane is not running", remedy="Start it.")

    class _Route:
        cap = vaults.Capability(True, detail="ok")

    def route(project=vaults.DEFAULT_PROJECT):
        r = _Route()
        r.cap = vaults.Capability(True, detail="ok") if state["up"] else down
        return r

    def put(path, key, value, *, project=vaults.DEFAULT_PROJECT):
        if not state["up"]:
            return down
        store[path] = value
        return vaults.Capability(True, detail="wrote")

    def get(path, key, *, project=vaults.DEFAULT_PROJECT):
        if not state["up"]:
            return None, down
        if path not in store:
            return None, vaults.Capability(False, detail=f"{path} has no value for '{key}'")
        return store[path], vaults.Capability(True, detail="read")

    monkeypatch.setattr(vaults, "vault_route", route)
    monkeypatch.setattr(vaults, "put_entry", put)
    monkeypatch.setattr(vaults, "get_entry", get)
    return store, state


def _files(root):
    return [os.path.join(d, f) for d, _s, fs in os.walk(root) for f in fs]


def test_a_saved_pair_is_in_vault_and_in_no_file(vault, tmp_path):
    store, _ = vault
    oc.save("google", "id-1", SECRET)
    assert store == {"hugmesh/oauth/google/client_id": "id-1",
                     "hugmesh/oauth/google/client_secret": SECRET}
    for f in _files(tmp_path):
        with open(f, "rb") as fh:
            assert SECRET.encode() not in fh.read(), f
    assert oc.status() == ({"google": True, "discord": False}, "")
    assert oc.env() == {"OAUTH_GOOGLE_CLIENT_ID": "id-1", "OAUTH_GOOGLE_CLIENT_SECRET": SECRET}


def test_nothing_is_stored_when_vault_is_down_and_the_reason_is_shown(vault, tmp_path):
    store, state = vault
    state["up"] = False
    with pytest.raises(oc.OAuthClientError) as e:
        oc.save("discord", "id-2", SECRET)
    assert "kind lane is not running" in str(e.value) and SECRET not in str(e.value)
    assert store == {} and _files(tmp_path) == []
    assert oc.env() == {}
    assert "kind lane is not running" in oc.start_note()


@pytest.mark.parametrize("cid,sec", [("", SECRET), ("id", ""), ("i d", SECRET), ("id", "a\nb")])
def test_empty_or_malformed_values_are_refused_before_vault_is_touched(vault, cid, sec):
    store, _ = vault
    with pytest.raises(oc.OAuthClientError):
        oc.save("google", cid, sec)
    assert store == {}


def test_a_start_reads_the_pair_but_a_preview_never_does(vault, tmp_path):
    oc.save("google", "id-1", SECRET)
    rows = [{"name": "mesh.example", "signin_methods": ["password", "google"]}]
    boot = LocalMeshBootstrap(str(tmp_path), LocalMeshBootstrapConfig(
        cluster_domain="mesh.example", domains=rows))
    node = boot._stack_node()
    started = node._build_env(write_overlays=True)
    assert started["OAUTH_GOOGLE_CLIENT_SECRET"] == SECRET
    assert started["APP_BFF_OAUTH_DOMAIN_METHODS"].startswith("mesh.example=")
    preview = node._build_env(write_overlays=False)
    assert "OAUTH_GOOGLE_CLIENT_SECRET" not in preview


def test_an_inherited_secret_never_reaches_a_mesh_that_did_not_choose_it(vault, tmp_path, monkeypatch):
    monkeypatch.setenv("OAUTH_GOOGLE_CLIENT_SECRET", "from-the-shell")
    boot = LocalMeshBootstrap(str(tmp_path), LocalMeshBootstrapConfig(
        cluster_domain="mesh.example", domains=[{"name": "mesh.example"}]))
    env = boot._stack_node()._build_env(write_overlays=True)
    assert "OAUTH_GOOGLE_CLIENT_SECRET" not in env


def test_the_box_empties_the_secret_field_and_refuses_when_busy_without_clearing(vault, monkeypatch):
    pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding")
    from hugmesh_studio.gui.pages._oauth_clients_box import OAuthClientsBox
    from hugmesh_studio.gui.qt import QtWidgets
    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication([])
    ran, busy = [], {"on": True}
    box = OAuthClientsBox(lambda fn, done, b: (done(fn()), ran.append(1)), lambda: busy["on"])
    box.client_id.setText("id-1")
    box.client_secret.setText(SECRET)
    box.submit()                                   # busy: nothing cleared, nothing sent
    assert ran == [] and box.client_secret.text() == SECRET
    assert "Try again" in box.msg.text()
    busy["on"] = False
    box.submit()
    assert box.client_secret.text() == "" and box.client_id.text() == ""
    assert "in Vault" in box.msg.text() and SECRET not in box.msg.text()
    assert vault[0]["hugmesh/oauth/google/client_secret"] == SECRET
    box.refresh()
    assert "Google: in Vault" in box.msg.text() and "Discord: nothing stored" in box.msg.text()
    vault[1]["up"] = False
    box.client_id.setText("id-2")
    box.client_secret.setText(SECRET)
    box.submit()
    assert "not running" in box.msg.text() and SECRET not in box.msg.text()
    del app
