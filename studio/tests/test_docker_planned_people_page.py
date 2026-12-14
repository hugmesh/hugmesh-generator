"""The local mesh page carries the people planned in its Users tab (2026-12-14): a
saved mesh's planned people come back on Load, a person added in the tab is in the
form the Start and Save read, and nothing needs a running mesh."""
from __future__ import annotations

import os

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio.core import local_mesh_bootstrap as lmb          # noqa: E402
from hugmesh_studio.tui import brand_step                            # noqa: E402

from test_localmesh_saved_meshes import page, qapp  # noqa: E402,F401 — fixtures by name

ALICE = {"username": "alice", "domain": "a.example", "roles": ["admin"], "email": ""}


def test_load_then_collect_keeps_the_planned_people(qapp, page):
    page.apply_bootstrap(lmb.LocalMeshBootstrapConfig(
        cluster_domain="a.example", planned_users=(dict(ALICE),)))
    assert page.collect_bootstrap().planned_users == (ALICE,)
    # loading another mesh replaces them, never merges
    page.apply_bootstrap(lmb.LocalMeshBootstrapConfig(cluster_domain="b.example"))
    assert page.collect_bootstrap().planned_users == ()


def test_a_person_added_in_the_users_tab_is_in_the_form(qapp, page):
    page.apply_bootstrap(lmb.LocalMeshBootstrapConfig(cluster_domain="a.example"))
    page._mesh_up = False                    # nothing is running
    s = page.brand_session()
    own = page.mesh_domains.own_name or "a.example"
    view = brand_step.brand_view(s, own, own=True)
    assert view.people_refusal() == ""
    assert view.add_person("dana", ["mod"]) == []
    got = page.collect_bootstrap().planned_users
    assert [p["username"] for p in got] == ["dana"]
