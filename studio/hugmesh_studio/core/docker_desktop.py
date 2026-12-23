"""Start Docker Desktop on Windows and wait for its engine (Qt-free).

Docker Desktop does not start with Windows by default, so "installed but the engine does
not answer" is the ordinary state of a freshly set-up PC. The Studio used to answer it
with instructions: start Docker Desktop, watch for its engine, restart the Studio.
"""
from __future__ import annotations

import os
import subprocess
import time
from typing import Callable

from . import platform_info

#: A first start creates its WSL distro, which takes minutes on a slow disk.
START_TIMEOUT_S = 300
POLL_S = 3

#: DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP: Docker Desktop must outlive the Studio.
OWN_PROCESS = 0x00000008 | 0x00000200

ISOLATED_ENV = "HUGMESH_STUDIO_NO_ELEVATION"


def desktop_exe(env: dict | None = None, *, exists: Callable = os.path.exists) -> str:
    """Docker Desktop's own program, or "" when it is not where its installer puts it."""
    env = os.environ if env is None else env
    roots = [os.path.join(env.get("ProgramFiles") or r"C:\Program Files", "Docker", "Docker")]
    if env.get("LOCALAPPDATA"):            # Docker Desktop's per-user install
        roots.append(os.path.join(env["LOCALAPPDATA"], "Programs", "DockerDesktop"))
    for root in roots:
        path = os.path.join(root, "Docker Desktop.exe")
        if exists(path):
            return path
    return ""


def start_and_wait(exe: str, *, popen: Callable | None = None, probe: Callable | None = None,
                   cancelled: Callable[[], bool] = lambda: False,
                   timeout: float = START_TIMEOUT_S, clock: Callable = time.monotonic,
                   sleep: Callable = time.sleep, env: dict | None = None) -> str:
    """Start ``exe`` and wait until `docker info` answers. "" on success, else a sentence
    for the person. Refuses in an isolated walk, which must never start real services."""
    env = os.environ if env is None else env
    if env.get(ISOLATED_ENV, "").strip().lower() not in ("", "0", "false", "no", "off"):
        return f"{ISOLATED_ENV} is set, so Docker Desktop was not started."
    probe = probe or platform_info.docker_probe
    try:
        (popen or subprocess.Popen)([exe], stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                    creationflags=OWN_PROCESS)
    except OSError as exc:
        return f"Windows could not start Docker Desktop: {exc}"
    end = clock() + timeout
    while not cancelled():
        if probe() == platform_info.DOCKER_OK:
            return ""
        if clock() >= end:
            return (f"Docker Desktop did not finish starting within {int(timeout // 60)} "
                    f"minutes. Look at its window for a question or an error (it may need "
                    f"this PC restarted), then press the button again.")
        sleep(POLL_S)
    return "Stopped waiting for Docker Desktop."
