"""Docker Desktop started from the first page, and the PATH a new install lands on.

Nothing real starts: Popen, the probe and the clock are fakes.
"""
from __future__ import annotations

import os

import pytest

from hugmesh_studio.core import docker_desktop as dd, platform_info as pi, windows_setup as ws


class Clock:
    def __init__(self):
        self.t = 0.0

    def __call__(self):
        return self.t

    def sleep(self, s):
        self.t += s


def _start(states, **kw):
    clock, ran, answers = Clock(), [], iter(states)
    kw.setdefault("env", {})
    out = dd.start_and_wait("dd.exe", popen=lambda a, **k: ran.append(a),
                            probe=lambda: next(answers), clock=clock, sleep=clock.sleep, **kw)
    return out, ran, clock


def test_it_starts_docker_and_waits_until_the_engine_answers():
    out, ran, clock = _start([pi.DOCKER_DOWN, pi.DOCKER_TIMEOUT, pi.DOCKER_OK])
    assert out == "" and ran == [["dd.exe"]]
    assert clock.t == 2 * dd.POLL_S


def test_docker_is_started_detached_so_it_outlives_the_studio():
    flags = []
    dd.start_and_wait("x", popen=lambda a, **k: flags.append(k["creationflags"]),
                      probe=lambda: pi.DOCKER_OK, env={})
    assert flags == [0x208]


def test_an_engine_that_never_answers_ends_with_a_sentence():
    out, _, clock = _start(iter(lambda: pi.DOCKER_DOWN, None), timeout=60)
    assert "did not finish starting within 1 minutes" in out and clock.t >= 60


def test_cancel_stops_the_wait():
    assert _start([], cancelled=lambda: True)[0] == "Stopped waiting for Docker Desktop."


def test_an_isolated_walk_never_starts_it():
    out, ran, _ = _start([], env={dd.ISOLATED_ENV: "1"})
    assert dd.ISOLATED_ENV in out and ran == []


def test_a_program_windows_refuses_to_start_is_said():
    def refuse(*a, **k):
        raise OSError("access denied")
    assert "access denied" in dd.start_and_wait("x", popen=refuse, env={})


def test_desktop_exe_is_found_where_either_installer_puts_it():
    env = {"ProgramFiles": "PF", "LOCALAPPDATA": "LAD"}
    machine = os.path.join("PF", "Docker", "Docker", "Docker Desktop.exe")
    user = os.path.join("LAD", "Programs", "DockerDesktop", "Docker Desktop.exe")
    assert dd.desktop_exe(env, exists=lambda p: p == machine) == machine
    assert dd.desktop_exe(env, exists=lambda p: p == user) == user
    assert dd.desktop_exe(env, exists=lambda p: False) == ""


# ── PATH ─────────────────────────────────────────────────────────────────────────────
def test_refresh_path_appends_only_what_is_new():
    env = {"PATH": os.pathsep.join(["A", "B"]), "ProgramFiles": "PF"}
    added = ws.refresh_path(env, registry=lambda: [os.pathsep.join(["B", "C", ""]), "C"],
                            exists=lambda p: False)
    assert added == ["C"]
    assert env["PATH"].split(os.pathsep) == ["A", "B", "C"]
    assert ws.refresh_path(env, registry=lambda: ["C"], exists=lambda p: False) == []


def test_refresh_path_finds_a_program_the_registry_does_not_list_yet():
    env = {"PATH": "A", "ProgramFiles": "PF"}
    docker = ws.known_paths(env)["docker"][0]
    ws.refresh_path(env, registry=lambda: [], exists=lambda p: p == docker)
    assert env["PATH"].split(os.pathsep) == ["A", os.path.dirname(docker)]


@pytest.mark.skipif(os.name != "nt", reason="reads the Windows registry")
def test_the_real_registry_path_is_read():
    env = {"PATH": ""}
    ws.refresh_path(env, exists=lambda p: False)
    assert any(p.lower().rstrip("\\").endswith("system32") for p in env["PATH"].split(os.pathsep))


def test_the_studio_start_refreshes_path_after_the_setup_window(monkeypatch, tmp_path):
    from hugmesh_studio import app
    order = []
    monkeypatch.setenv("HUGMESH_STUDIO_STATE_DIR", str(tmp_path))
    monkeypatch.setattr(ws, "probe_virtualization", lambda: ws.VirtFacts())
    monkeypatch.setattr(ws, "detect", lambda f: {})
    monkeypatch.setattr(ws, "refresh_path", lambda: order.append("path"))

    class Dialog:
        def __init__(self, *a, **k):
            pass

        def exec(self):
            order.append("window")
    assert app._offer_windows_setup(True, osname="nt", dialog=Dialog)
    assert order == ["window", "path"]
