"""Mesh health watch: what a person running the mesh should be TOLD about.

Why it exists. On a loaded host the Linux low-memory killer (earlyoom / the kernel) can SIGTERM a
mesh container, and the mesh quietly degrades: the gateways lose Cassandra, a BFF keeps dialling a
dead address, the site answers 502. Nothing told the person running it. This module turns the facts
that already exist (``/proc/meminfo`` and ``docker ps``) into a short list of events the tray shows
as desktop notifications.

What it reports (each once per occurrence, never every poll):

* ``memory`` — available RAM under the host reserve, or swap nearly full (the thresholds the build
  preflight already uses, :mod:`host_resources`). Re-announced at most every ``cooldown_s``.
* ``stopped`` — a mesh container is exited with a non-zero code. 143 and 137 are SIGTERM and SIGKILL:
  the signature of the low-memory killer, so the message says so and suggests freeing memory.
* ``unhealthy`` — a container's health check is failing.
* ``restarting`` — a container is in a restart loop.
* ``docker-down`` — Docker stopped answering after it had answered (the mesh is down, not just one
  service).

What it never does: stop, start, restart or change anything. It only reads, and a read that fails
is "unknown", never "healthy" and never a spurious alarm.

The two inputs are injectable (``runner`` for docker, ``meminfo`` for the host) so tests drive exact
states without a daemon.
"""
from __future__ import annotations

import re
import subprocess
import time
from dataclasses import dataclass
from typing import Callable

from . import host_resources

WARNING = "warning"
CRITICAL = "critical"

# SIGTERM / SIGKILL exit codes: what the low-memory killer (earlyoom, the kernel) leaves behind.
_KILLED_CODES = {143: "SIGTERM", 137: "SIGKILL"}

# Memory below this is CRITICAL rather than a warning: the host is about to start killing things.
CRITICAL_AVAILABLE_BYTES = 2 * host_resources.GIB

DEFAULT_COOLDOWN_S = 30 * 60

_EXITED = re.compile(r"^Exited \((-?\d+)\)")


@dataclass(frozen=True)
class HealthEvent:
    key: str
    severity: str
    title: str
    message: str


def _default_runner(project: str, timeout: float = 6.0) -> list[tuple[str, str]] | None:
    """``[(container name, docker status text)]`` for a compose project, or None when docker did
    not answer (not installed, daemon down, timed out)."""
    try:
        r = subprocess.run(
            ["docker", "ps", "-a", "--filter", f"label=com.docker.compose.project={project}",
             "--format", "{{.Names}}\t{{.Status}}"],
            capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        return None
    if r.returncode != 0:
        return None
    rows = []
    for line in r.stdout.splitlines():
        name, _, status = line.partition("\t")
        if name:
            rows.append((name.strip(), status.strip()))
    return rows


def _short(name: str, project: str) -> str:
    """``hugmesh-local-cassandra-1`` -> ``cassandra``."""
    s = name
    if s.startswith(project + "-"):
        s = s[len(project) + 1:]
    return re.sub(r"-\d+$", "", s)


def classify(status: str) -> str:
    """One word for a docker status text: ok | stopped:<code> | unhealthy | restarting | other."""
    m = _EXITED.match(status)
    if m:
        code = int(m.group(1))
        return "ok" if code == 0 else f"stopped:{code}"
    if status.startswith("Restarting"):
        return "restarting"
    if "(unhealthy)" in status:
        return "unhealthy"
    return "ok"


class MeshHealthMonitor:
    def __init__(self, projects=(), *, runner: Callable[[str], list | None] | None = None,
                 meminfo: Callable[[], dict] | None = None, cooldown_s: float = DEFAULT_COOLDOWN_S,
                 clock: Callable[[], float] = time.monotonic):
        self.projects = tuple(p for p in projects if p)
        self._runner = runner or _default_runner
        self._meminfo = meminfo or host_resources._meminfo_fresh
        self._cooldown_s = cooldown_s
        self._clock = clock
        self._bad: dict[str, str] = {}          # container -> last bad class we announced
        self._seen_docker = False
        self._docker_down_announced = False
        self._memory_at: float | None = None

    # ---- host memory -----------------------------------------------------------------------
    def _memory_event(self) -> HealthEvent | None:
        mi = self._meminfo()
        if not mi:
            return None
        warnings = host_resources.low_memory_warnings(mi)
        if not warnings:
            self._memory_at = None
            return None
        now = self._clock()
        if self._memory_at is not None and now - self._memory_at < self._cooldown_s:
            return None
        self._memory_at = now
        avail = mi.get("MemAvailable")
        critical = avail is not None and avail < CRITICAL_AVAILABLE_BYTES
        return HealthEvent(
            "memory", CRITICAL if critical else WARNING,
            "Low memory — the mesh may be stopped",
            warnings[0] + " When memory runs out the system can stop mesh services "
            "(the database first); close other apps or lower the resource limits.")

    # ---- mesh containers -------------------------------------------------------------------
    def _container_events(self) -> list[HealthEvent]:
        events: list[HealthEvent] = []
        for project in self.projects:
            rows = self._runner(project)
            if rows is None:
                if self._seen_docker and not self._docker_down_announced:
                    self._docker_down_announced = True
                    events.append(HealthEvent(
                        "docker-down", CRITICAL, "Docker is not answering",
                        "The mesh containers cannot be read, so the mesh is probably down. "
                        "Start Docker, then start the mesh from the tray."))
                continue
            self._seen_docker = True
            self._docker_down_announced = False
            current: dict[str, str] = {}
            for name, status in rows:
                current[name] = classify(status)
            for name, cls in current.items():
                if cls == "ok":
                    self._bad.pop(name, None)
                    continue
                if self._bad.get(name) == cls:
                    continue            # already announced this exact state
                self._bad[name] = cls
                events.append(self._event_for(project, name, cls))
            for gone in [n for n in self._bad if n.startswith(project + "-") and n not in current]:
                self._bad.pop(gone, None)
        return events

    @staticmethod
    def _event_for(project: str, name: str, cls: str) -> HealthEvent:
        short = _short(name, project)
        if cls.startswith("stopped:"):
            code = int(cls.split(":", 1)[1])
            sig = _KILLED_CODES.get(code)
            if sig:
                return HealthEvent(
                    f"stopped:{name}", CRITICAL, f"{short} was stopped by the system",
                    f"{short} received {sig} (exit {code}) — usually the low-memory killer. "
                    "Free memory, then start the mesh again from the tray.")
            return HealthEvent(f"stopped:{name}", CRITICAL, f"{short} stopped",
                               f"{short} exited with code {code}. See its logs in the tray.")
        if cls == "restarting":
            return HealthEvent(f"restarting:{name}", WARNING, f"{short} keeps restarting",
                               f"{short} is in a restart loop. See its logs in the tray.")
        return HealthEvent(f"unhealthy:{name}", WARNING, f"{short} is unhealthy",
                           f"{short}'s health check is failing.")

    # ---- public ----------------------------------------------------------------------------
    def poll(self) -> list[HealthEvent]:
        """New events since the last poll (each occurrence once). Never raises."""
        events: list[HealthEvent] = []
        try:
            mem = self._memory_event()
            if mem:
                events.append(mem)
        except Exception:               # a watcher must never take the tray down
            pass
        try:
            events.extend(self._container_events())
        except Exception:
            pass
        return events


def summarize(events: list[HealthEvent], max_each: int = 3) -> list[HealthEvent]:
    """Cap a burst: more than ``max_each`` container events collapse into one notification, so a
    whole-mesh outage is one message rather than thirty."""
    mem = [e for e in events if e.key == "memory" or e.key == "docker-down"]
    rest = [e for e in events if e not in mem]
    if len(rest) <= max_each:
        return mem + rest
    names = ", ".join(e.title.split(" ")[0] for e in rest[:8])
    more = "" if len(rest) <= 8 else f" and {len(rest) - 8} more"
    sev = CRITICAL if any(e.severity == CRITICAL for e in rest) else WARNING
    return mem + [HealthEvent(
        "many", sev, f"{len(rest)} mesh services need attention",
        f"{names}{more}. Open the tray to see each service's status and logs.")]
