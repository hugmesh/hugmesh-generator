"""People planned for a Docker mesh that is not running yet (2026-12-14).

The operator: "It's also impossible to use the users tab when it has to connect to a
mesh that you're making and not yet running." The Docker route's planned list refused
and the running-mesh box needs a running mesh, so a mesh being made could not be given
anyone. Now the planned people live in the mesh's record and are made on the mesh when
it starts (core/docker_people).

The account calls run the REAL client against tests/scripts/casdoor_stub.py, as
test_mesh_accounts does, so "created" means the stub's store holds it.
"""
from __future__ import annotations

import json
import os
from types import SimpleNamespace

import pytest

from _casdoor_stub import stub  # noqa: F401  (the fixture)
from test_mesh_accounts import ADMIN_PW, _gd, cas  # noqa: F401
from hugmesh_studio.core import docker_people as dp
from hugmesh_studio.core import mesh_accounts as ma
from hugmesh_studio.core.config import Domain
from hugmesh_studio.core.local_mesh_bootstrap import LocalMeshBootstrapConfig
from hugmesh_studio.core.local_mesh_domains import LocalMeshDomains
from hugmesh_studio.tui import brand_step
from hugmesh_studio.tui.superbrand_step import session_for


def _session(gen, cfg=None):
    st = LocalMeshDomains(domains=[Domain(name="mesh.example"),
                                   Domain(name="shop.example", title="Shop")],
                          own_name="mesh.example")
    cfg = cfg or LocalMeshBootstrapConfig(cluster_domain="mesh.example")
    return cfg, session_for(SimpleNamespace(), "docker", (cfg, st), gen)


# ── the Users tab plans people on a mesh that is not running ──────────────────────────
def test_the_docker_route_plans_people_instead_of_refusing(tmp_path):
    cfg, s = _session(str(tmp_path))
    own = brand_step.brand_view(s, "mesh.example", own=True)
    shop = brand_step.brand_view(s, "shop.example")
    assert own.people_refusal() == ""
    assert "made on this mesh when it starts" in own.people_note()
    assert own.add_person("alice", ["admin"], "alice@mesh.example") == []
    assert shop.add_person("bob", [], "") == []
    assert own.add_person("root2", ["superadmin"]) == []
    # the record is what the tab edited
    assert [p["username"] for p in cfg.planned_users] == ["alice", "bob", "root2"]
    assert cfg.planned_users[1] == {"username": "bob", "domain": "shop.example",
                                    "roles": ["user"], "email": ""}
    assert cfg.planned_users[2]["domain"] == "mesh.example"
    assert [u.username for u in shop.people()] == ["bob"]
    assert {u.username for u in own.people()} == {"alice", "root2"}
    # one name, one person, across the mesh
    assert any("already a person" in p for p in shop.add_person("alice"))
    assert shop.remove_person("bob") == []
    assert [p["username"] for p in cfg.planned_users] == ["alice", "root2"]


def test_only_roles_the_mesh_can_grant_are_offered(tmp_path):
    _, s = _session(str(tmp_path))
    own = brand_step.brand_view(s, "mesh.example", own=True)
    shop = brand_step.brand_view(s, "shop.example")
    assert "games-services" not in own.person_roles()
    assert set(own.person_roles()) == set(dp.ROLE_TO_CASDOOR)
    assert "superadmin" not in shop.person_roles()
    assert all(dp.ROLE_TO_CASDOOR[r] in ma.GRANTABLE_ROLES for r in dp.ROLE_TO_CASDOOR)


def test_planned_people_survive_the_saved_record(tmp_path):
    cfg, s = _session(str(tmp_path))
    brand_step.brand_view(s, "shop.example").add_person("bob", ["mod"], "b@x.example")
    d = json.loads(json.dumps(cfg.to_dict()))
    back = LocalMeshBootstrapConfig.from_dict(d)
    assert back.planned_users == cfg.planned_users
    # junk in a hand-edited record is dropped, never invented
    d["planned_users"] = [{"username": ""}, "x", 3, {"username": "eve", "roles": "admin"}]
    back = LocalMeshBootstrapConfig.from_dict(d)
    assert back.planned_users == ({"username": "eve", "domain": "", "roles": ["admin"],
                                   "email": ""},)
    # a record from before this field loads with nobody planned
    d.pop("planned_users")
    assert LocalMeshBootstrapConfig.from_dict(d).planned_users == ()


# ── made on the mesh when it starts ──────────────────────────────────────────────────
def _cfg_with_people():
    return LocalMeshBootstrapConfig(
        cluster_domain="mesh.example",
        domains=({"name": "mesh.example", "title": "", "idp": "superdomain",
                  "optional_services": []},
                 {"name": "shop.example", "title": "Shop", "idp": "superdomain",
                  "optional_services": []}),
        planned_users=({"username": "alice", "domain": "mesh.example",
                        "roles": ["admin", "user"], "email": "a@mesh.example"},
                       {"username": "bob", "domain": "shop.example", "roles": ["user"],
                        "email": ""}))


def test_a_started_mesh_gets_each_planned_person_once(cas, tmp_path):
    url, _ = cas()
    gd = _gd(tmp_path)
    lines: list[str] = []
    env = {"CASDOOR_URL": url}
    assert dp.create_planned_people(_cfg_with_people(), gd, lines.append, env=env,
                                    sleep=lambda s: None)
    cd = ma.CasdoorAdmin(url)
    cd.login(ADMIN_PW)
    alice, bob = cd.get_user("alice"), cd.get_user("bob")
    assert alice is not None and bob is not None
    assert (bob.get("properties") or {}).get(ma.DOMAIN_PROPERTY) == "shop.example"
    admins = next(r for r in cd.roles() if r.get("name") == "ROLE_ADMIN")
    assert "hugmesh/alice" in (admins.get("users") or [])
    assert "hugmesh/bob" not in (admins.get("users") or [])
    text = "\n".join(lines)
    assert "alice: created" in text and "bob: created" in text
    assert "Issue a temporary password" in text
    # a second start changes nobody
    again: list[str] = []
    assert dp.create_planned_people(_cfg_with_people(), gd, again.append, env=env,
                                    sleep=lambda s: None)
    assert "alice: already on the mesh" in "\n".join(again)
    assert "bob: already on the mesh" in "\n".join(again)


def test_no_password_reaches_the_log(cas, tmp_path, monkeypatch):
    url, _ = cas()
    gd = _gd(tmp_path)
    made: list[str] = []
    real = ma.generate_password

    def spy():
        made.append(real())
        return made[-1]
    monkeypatch.setattr(ma, "generate_password", spy)
    lines: list[str] = []
    dp.create_planned_people(_cfg_with_people(), gd, lines.append,
                             env={"CASDOOR_URL": url}, sleep=lambda s: None)
    assert len(made) == 2
    text = "\n".join(lines)
    assert ADMIN_PW not in text
    assert not any(pw in text for pw in made)


def test_a_casdoor_that_never_answers_leaves_people_out_with_the_reason(tmp_path):
    gd = _gd(tmp_path)
    lines: list[str] = []
    slept: list[float] = []
    ok = dp.create_planned_people(_cfg_with_people(), gd, lines.append,
                                  env={"CASDOOR_URL": "http://127.0.0.1:9"},
                                  sleep=slept.append, attempts=3)
    assert ok is False
    assert len(slept) == 2                       # waited, then gave up, once per Casdoor
    assert "alice: not created" in "\n".join(lines)
    assert "bob: not created" in "\n".join(lines)


def test_nobody_planned_makes_no_call(tmp_path):
    lines: list[str] = []
    assert dp.create_planned_people(LocalMeshBootstrapConfig(), str(tmp_path),
                                    lines.append, opener=object()) is True
    assert lines == []


def test_every_start_path_makes_the_planned_people(monkeypatch, tmp_path):
    """Generate && start, a saved mesh's Start and a restore each end in the same call,
    and only when the mesh started."""
    from hugmesh_studio.core import local_mesh_bootstrap as lmb
    calls = []
    monkeypatch.setattr(dp, "create_planned_people",
                        lambda cfg, gd, note, **kw: calls.append(cfg.planned_users))
    boot = lmb.LocalMeshBootstrap(str(tmp_path), _cfg_with_people())
    boot._planned_people(True, lambda s: None)
    boot._planned_people(False, lambda s: None)
    assert len(calls) == 1
    src = open(lmb.__file__, encoding="utf-8").read()
    for verb in ("def up(", "def start_saved(", "def restore("):
        body = src.split(verb, 1)[1].split("\n    def ", 1)[0]
        assert "self._planned_people(ok, _note)" in body, verb


# ── the window: the page's form carries them, and the tab can add them ──────────────
def test_the_window_plans_a_person_on_a_mesh_that_is_not_running(tmp_path):
    pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding installed")
    os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
    from hugmesh_studio.gui.pages._people_tab import PeopleTab
    from hugmesh_studio.gui.qt import QtWidgets
    app = QtWidgets.QApplication.instance() or QtWidgets.QApplication([])
    cfg, s = _session(str(tmp_path))
    tab = PeopleTab()
    tab.resize(720, 760)
    tab.set_view(brand_step.brand_view(s, "shop.example"))
    tab.show()
    app.processEvents()
    assert tab.plan_box.isVisible() and not tab.plan_refusal.isVisible()
    assert tab.plan_add.isEnabled() and tab.plan_name.isEnabled()
    tab.plan_name.setText("carol")
    tab.plan_role_boxes["mod"].setChecked(True)
    tab.plan_add.click()
    app.processEvents()
    assert tab.plan_table.rowCount() == 1
    assert tab.plan_table.item(0, 0).text() == "carol"
    assert cfg.planned_users == ({"username": "carol", "domain": "shop.example",
                                  "roles": ["mod"], "email": ""},)
    shot = os.environ.get("HUGMESH_PLANNED_PEOPLE_SHOT", "")
    if shot:
        tab.grab().save(shot)
    tab.close()


# ── a person who signs in with Google or Discord (2026-12-24) ─────────────────────────
def test_a_person_can_be_planned_with_a_google_or_discord_sign_in(tmp_path):
    cfg, s = _session(str(tmp_path))
    own = brand_step.brand_view(s, "mesh.example", own=True)
    assert own.add_person("gina", [], "gina@gmail.example", signin="google") == []
    assert own.add_person("dee", [], "", signin="discord", handle="Dee_99") == []
    gina, dee = cfg.planned_users[0], cfg.planned_users[1]
    # a Google person with no handle typed takes their email; a Discord name is lowercased
    assert gina["registration"] == "gmail"
    assert gina["signin_handles"] == {"google": "gina@gmail.example"}
    assert dee["registration"] == "discord" and dee["signin_handles"] == {"discord": "dee_99"}
    # a password person keeps the old bytes: no new keys
    assert own.add_person("pw", [], "") == []
    assert cfg.planned_users[2] == {"username": "pw", "domain": "mesh.example",
                                    "roles": ["user"], "email": ""}
    # the view reads them back
    assert {u.username: u.signin_handles for u in own.people()}["dee"] == {"discord": "dee_99"}


def test_a_sign_in_method_without_a_usable_handle_is_refused(tmp_path):
    cfg, s = _session(str(tmp_path))
    own = brand_step.brand_view(s, "mesh.example", own=True)
    assert any("Google account" in p for p in own.add_person("a", [], "", signin="google"))
    assert any("Discord username" in p for p in own.add_person("b", [], "", signin="discord"))
    assert own.add_person("c", [], "", signin="discord", handle="Not A Name!")
    assert any("Not a way to sign in" in p for p in own.add_person("d", [], "", signin="x"))
    assert cfg.planned_users == ()


def test_a_started_mesh_makes_the_provider_person_with_their_handle(cas, tmp_path):
    url, _ = cas()
    gd = _gd(tmp_path)
    cfg = LocalMeshBootstrapConfig(cluster_domain="mesh.example")
    cfg.planned_users = ({"username": "gina", "domain": "", "roles": ["user"], "email": "",
                          "registration": "gmail",
                          "signin_handles": {"google": "gina@gmail.example"}},)
    lines: list[str] = []
    assert dp.create_planned_people(cfg, gd, lines.append, env={"CASDOOR_URL": url},
                                    sleep=lambda s: None)
    cd = ma.CasdoorAdmin(url)
    cd.login(ADMIN_PW)
    gina = cd.get_user("gina")
    assert gina["email"] == "gina@gmail.example"
    assert (gina.get("properties") or {}).get("signin_google") == "gina@gmail.example"
    text = "\n".join(lines)
    assert "sign in with Google" in text and "Issue a temporary password" in text
