#!/usr/bin/env python3
"""hugmesh-control-agent: the Docker lane's narrow control agent (hugmesh-generator#1626).

The admin console's Node and services tab offers start, stop and restart for the services of a
Docker mesh. The web tier never gets the Docker socket: only this agent mounts it, and it answers
a fixed, allow-listed verb set over a small authenticated HTTP API on an internal network that
only admin-bff shares.

What it will do, and nothing else:

  GET  /v1/units                       the services of THIS compose project, with their containers
  POST /v1/units/<service>/<verb>      verb in start | stop | restart, for THIS project's service

Guardrails, each tested in test_agent.py:

  * Only containers labelled with the agent's OWN compose project (read from its own container,
    or HUGMESH_COMPOSE_PROJECT) are listed or touched. Another project on the same Docker host is
    invisible.
  * No create, exec, pull, kill, remove, rename or any other Docker call: the Docker client here
    can only send the three verbs above plus two reads.
  * One-shot jobs (restart policy "no" or "on-failure") are listed but not controllable: starting
    a finished init job would run it again.
  * The agent never controls itself. The console's own path (admin-bff and its database, the identity server and the
    gateway chain) can be restarted but never stopped, so an admin cannot lock themselves out.
  * Every request needs the bearer token this agent mints at start into a file on a volume that
    only admin-bff mounts (read-only). Compared in constant time.
  * No secret is returned: no environment, no mounts, no labels beyond the service name.

Standard library only: compose runs it on the stock python:alpine image, with this file mounted
read-only, so nothing is built for it.
"""

from __future__ import annotations

import hmac
import http.client
import json
import os
import re
import secrets
import socket
import sys
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERBS = ("start", "stop", "restart")
PROJECT_LABEL = "com.docker.compose.project"
SERVICE_LABEL = "com.docker.compose.service"
ONESHOT_LABEL = "com.docker.compose.oneoff"
SERVICE_RE = re.compile(r"^[a-z0-9][a-z0-9_.-]{0,62}$")
PROJECT_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,62}$")
# Services that carry the admin console itself. Restart is allowed (they come back); stop is not.
DEFAULT_PROTECTED = (
    "hugmesh-control-agent",
    "hugmesh-admin-bff-api",
    "admin-bff-db",
    "casdoor",
    "casdoor-db",
    "hugmesh-pki-gateway",
    "hugmesh-be-gateway",
    "hugmesh-fe-gateway",
    "hugmesh-https-front",
)
# The agent itself: listed, never controlled (a restart would cut its own answer off).
SELF_SERVICE = "hugmesh-control-agent"
STOP_TIMEOUT_S = 20


class DockerError(Exception):
    def __init__(self, status: int, message: str):
        super().__init__(message)
        self.status = status


class _UnixConnection(http.client.HTTPConnection):
    def __init__(self, path: str, timeout: float):
        super().__init__("localhost", timeout=timeout)
        self._path = path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._path)
        self.sock = s


class DockerClient:
    """The ONLY Docker calls this agent can make. There is no generic request method on purpose."""

    def __init__(self, socket_path: str, timeout: float = 60.0):
        self.socket_path = socket_path
        self.timeout = timeout

    def _call(self, method: str, path: str):
        conn = _UnixConnection(self.socket_path, self.timeout)
        try:
            conn.request(method, path, headers={"Host": "docker"})
            resp = conn.getresponse()
            body = resp.read()
        finally:
            conn.close()
        if resp.status >= 400:
            try:
                msg = json.loads(body).get("message", "")
            except ValueError:
                msg = ""
            raise DockerError(resp.status, msg or f"docker answered {resp.status}")
        if not body:
            return None
        try:
            return json.loads(body)
        except ValueError:
            return None

    def list_project(self, project: str):
        filters = json.dumps({"label": [f"{PROJECT_LABEL}={project}"]})
        return self._call("GET", "/containers/json?all=1&filters=" + urllib.parse.quote(filters)) or []

    def inspect(self, container_id: str):
        return self._call("GET", f"/containers/{_cid(container_id)}/json") or {}

    def start(self, container_id: str):
        return self._call("POST", f"/containers/{_cid(container_id)}/start")

    def stop(self, container_id: str):
        return self._call("POST", f"/containers/{_cid(container_id)}/stop?t={STOP_TIMEOUT_S}")

    def restart(self, container_id: str):
        return self._call("POST", f"/containers/{_cid(container_id)}/restart?t={STOP_TIMEOUT_S}")


def _cid(container_id: str) -> str:
    if not re.fullmatch(r"[0-9a-f]{12,64}", container_id or ""):
        raise DockerError(400, "bad container id")
    return container_id


class Agent:
    def __init__(self, docker, project: str, protected=DEFAULT_PROTECTED):
        if not PROJECT_RE.fullmatch(project or ""):
            raise ValueError(f"not a compose project name: {project!r}")
        self.docker = docker
        self.project = project
        self.protected = frozenset(protected)

    def _containers(self):
        out = []
        for c in self.docker.list_project(self.project):
            labels = c.get("Labels") or {}
            # Docker filtered by label already; check again so a filter bug can never widen scope.
            if labels.get(PROJECT_LABEL) != self.project:
                continue
            service = labels.get(SERVICE_LABEL, "")
            if not SERVICE_RE.fullmatch(service) or labels.get(ONESHOT_LABEL) == "True":
                continue
            out.append((service, c))
        return out

    def units(self):
        by_service: dict[str, list] = {}
        for service, c in self._containers():
            info = self.docker.inspect(c["Id"])
            state = info.get("State") or {}
            policy = ((info.get("HostConfig") or {}).get("RestartPolicy") or {}).get("Name") or "no"
            health = (state.get("Health") or {}).get("Status") or ""
            by_service.setdefault(service, []).append({
                "name": (c.get("Names") or ["/" + c["Id"][:12]])[0].lstrip("/"),
                "image": c.get("Image", ""),
                "state": c.get("State", state.get("Status", "")),
                "status": c.get("Status", ""),
                "health": health,
                "startedAt": state.get("StartedAt", ""),
                "restartCount": info.get("RestartCount", 0),
                "longRunning": policy in ("always", "unless-stopped"),
            })
        units = []
        for service in sorted(by_service):
            containers = sorted(by_service[service], key=lambda x: x["name"])
            long_running = all(x["longRunning"] for x in containers)
            for x in containers:
                del x["longRunning"]
            verbs = []
            if long_running and service != SELF_SERVICE:
                verbs = ["start", "restart"] if service in self.protected else list(VERBS)
            units.append({
                "service": service,
                "kind": "service" if long_running else "job",
                "protected": service in self.protected,
                "verbs": verbs,
                "containers": containers,
            })
        return {"project": self.project, "units": units}

    def act(self, service: str, verb: str):
        if verb not in VERBS:
            raise DockerError(400, "verb must be start, stop or restart")
        if not SERVICE_RE.fullmatch(service or ""):
            raise DockerError(400, "bad service name")
        unit = next((u for u in self.units()["units"] if u["service"] == service), None)
        if unit is None:
            raise DockerError(404, "no such service in this mesh")
        if verb not in unit["verbs"]:
            if unit["kind"] == "job":
                raise DockerError(409, "a one-shot job cannot be started, stopped or restarted here")
            if service == SELF_SERVICE:
                raise DockerError(409, "the control agent cannot control itself")
            raise DockerError(409, "this service carries the admin console, so it can be restarted but not stopped")
        ids = [c["Id"] for s, c in self._containers() if s == service]
        for cid in ids:
            getattr(self.docker, verb)(cid)
        return {"service": service, "verb": verb, "containers": len(ids)}


def own_project(docker, hostname: str) -> str:
    explicit = os.environ.get("HUGMESH_COMPOSE_PROJECT", "").strip()
    if explicit:
        return explicit
    # A container's hostname is its short id unless compose set one; ask Docker for our labels.
    if not re.fullmatch(r"[0-9a-f]{12,64}", hostname):
        raise SystemExit("hugmesh-control-agent: set HUGMESH_COMPOSE_PROJECT (hostname is not a container id)")
    info = docker.inspect(hostname)
    project = ((info.get("Config") or {}).get("Labels") or {}).get(PROJECT_LABEL, "")
    if not project:
        raise SystemExit("hugmesh-control-agent: not started by compose; set HUGMESH_COMPOSE_PROJECT")
    return project


def mint_token(path: str) -> str:
    token = secrets.token_urlsafe(32)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="ascii") as f:
        f.write(token)
    # admin-bff runs as a non-root user and reads it from a read-only mount; the volume is shared
    # with no other service.
    os.chmod(tmp, 0o444)
    os.replace(tmp, path)
    return token


def make_handler(agent: Agent, token: str):
    expected = ("Bearer " + token).encode()

    class Handler(BaseHTTPRequestHandler):
        server_version = "hugmesh-control-agent"
        sys_version = ""

        def log_message(self, fmt, *args):  # one line per request, never headers
            sys.stderr.write("[control-agent] %s %s\n" % (self.command, self.path.split("?")[0]))

        def _send(self, status: int, body: dict):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def _authorised(self) -> bool:
            got = (self.headers.get("Authorization") or "").encode()
            if not hmac.compare_digest(got, expected):
                self._send(401, {"error": "unauthorised"})
                return False
            return True

        def _guard(self, fn):
            try:
                self._send(200, fn())
            except DockerError as e:
                status = e.status if e.status in (400, 404, 409) else 502
                self._send(status, {"error": str(e) if status != 502 else "docker refused the call"})
            except (OSError, http.client.HTTPException):
                self._send(502, {"error": "docker is unreachable"})

        def do_GET(self):
            if self.path == "/healthz":
                self._send(200, {"ok": True})
                return
            if not self._authorised():
                return
            if self.path != "/v1/units":
                self._send(404, {"error": "not found"})
                return
            self._guard(agent.units)

        def do_POST(self):
            if not self._authorised():
                return
            m = re.fullmatch(r"/v1/units/([^/]+)/([a-z]+)", self.path)
            if not m:
                self._send(404, {"error": "not found"})
                return
            service, verb = urllib.parse.unquote(m.group(1)), m.group(2)
            self._guard(lambda: agent.act(service, verb))

        def _refuse(self):
            self._send(405, {"error": "method not allowed"})

        do_PUT = do_DELETE = do_PATCH = _refuse

    return Handler


def main() -> int:
    sock = os.environ.get("CONTROL_AGENT_DOCKER_SOCKET", "/var/run/docker.sock")
    token_file = os.environ.get("CONTROL_AGENT_TOKEN_FILE", "/run/hugmesh-control/token")
    port = int(os.environ.get("CONTROL_AGENT_PORT", "8099"))
    docker = DockerClient(sock)
    for _ in range(30):
        try:
            project = own_project(docker, socket.gethostname())
            break
        except (OSError, http.client.HTTPException):
            time.sleep(2)
    else:
        print("hugmesh-control-agent: the Docker socket is not reachable", file=sys.stderr)
        return 1
    agent = Agent(docker, project)
    token = mint_token(token_file)
    print(f"[control-agent] serving compose project {project} on :{port}", file=sys.stderr)
    ThreadingHTTPServer(("0.0.0.0", port), make_handler(agent, token)).serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
