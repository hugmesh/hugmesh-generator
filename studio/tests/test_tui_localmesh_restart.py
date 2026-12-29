"""tui — the Local Docker mesh choice's third entry, RESTART a mesh made before
(the operator, 2026-12-28), Qt-free.

The window's twin is tests/test_localmesh_restart_step.py; test_tui_gui_parity pins
that the choices and their titles match. The text screen does not run a bring-up
(issue #519), so its restart screen lists the saved meshes with what a restart does
now and hands over the ``mesh-restart ID`` command for the one picked — refusing,
with the reason, one that cannot restart.
"""
import socket

import pytest

from hugmesh_studio.core import saved_meshes as sm
from hugmesh_studio.core.local_mesh_bootstrap import LocalMeshBootstrapConfig
from hugmesh_studio.tui import journey, localmesh


@pytest.fixture(autouse=True)
def _isolated_state_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path / "state"))


def _at_choice(gen) -> journey.Journey:
    j = journey.Journey(gen)
    j.feed("")                     # welcome -> mode
    j.feed("1")                    # Local Docker mesh
    assert j.slug == "localmesh"
    return j


def _save(gen, label, rec_id):
    rec = sm.SavedMesh(id=rec_id, label=label, generator_dir=gen,
                       hostname=socket.gethostname(),
                       config=sm.config_for_record(LocalMeshBootstrapConfig()),
                       volumes={"inventory": [{"name": "hugmesh-local_v0"}]},
                       last_seen={"compose_running": True})
    sm.save(rec)
    return rec


def test_restart_is_the_third_choice():
    assert [cid for cid, _t in localmesh.LOCALMESH_CHOICES] == [
        "join", "generate", "restart"]
    assert localmesh.LOCALMESH_DEFAULT_CHOICE == "join"


def test_no_saved_mesh_says_how_to_get_one(tmp_path, monkeypatch):
    j = _at_choice(str(tmp_path))
    j.feed("3")
    assert j.screen().stage == "restart"
    assert "No mesh made before is saved" in "\n".join(j.lines())
    j.feed("")
    assert j.screen().stage == "choice"


def test_a_running_mesh_gets_the_restart_command(tmp_path, monkeypatch):
    gen = str(tmp_path)
    rec = _save(gen, "earlier mesh", "20261220-000000-aaaaaa")
    monkeypatch.setattr(sm, "probe_state", lambda r: dict(
        volumes_present=True, images_present=True, mesh_running=True))
    j = _at_choice(gen)
    j.feed("3")
    text = "\n".join(j.lines())
    assert "earlier mesh" in text and "stops it" in text
    j.feed("1")
    assert j.status.endswith(
        f"python3 -m hugmesh_studio.core.local_mesh_bootstrap mesh-restart {rec.id}")


def test_one_that_cannot_restart_says_why(tmp_path, monkeypatch):
    gen = str(tmp_path)
    _save(gen, "earlier mesh", "20261220-000000-aaaaaa")
    monkeypatch.setattr(sm, "probe_state", lambda r: dict(
        volumes_present=True, images_present=True, mesh_running=None))
    j = _at_choice(gen)
    j.feed("3")
    j.feed("1")
    assert j.status.startswith("cannot restart ‘earlier mesh’: Docker did not answer")
    assert "mesh-restart" not in j.status


def test_check_again_re_reads(tmp_path, monkeypatch):
    gen = str(tmp_path)
    _save(gen, "earlier mesh", "20261220-000000-aaaaaa")
    answers = iter([None, True])
    monkeypatch.setattr(sm, "probe_state", lambda r: dict(
        volumes_present=True, images_present=True, mesh_running=next(answers)))
    j = _at_choice(gen)
    j.feed("3")
    assert "Docker did not answer" in "\n".join(j.lines())
    j.feed("c")
    assert "stops it" in "\n".join(j.lines())
