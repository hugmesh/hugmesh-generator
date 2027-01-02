"""Tests for the Docker lane's control agent (hugmesh-generator#1626).

Run: python3 -I -m unittest discover -s tests/stack/control-agent -p 'test_*.py'
(tests/stack/test-control-agent.sh does this). No Docker needed: a fake Docker client stands in
for the guardrail tests, and a throwaway unix socket server for the wire tests.
"""

import http.client
import json
import os
import socket
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import agent as A  # noqa: E402

PROJECT = "hugmesh-local"


def ctr(cid, service, project=PROJECT, state="running", oneoff=False):
    labels = {A.PROJECT_LABEL: project, A.SERVICE_LABEL: service}
    if oneoff:
        labels[A.ONESHOT_LABEL] = "True"
    return {"Id": cid, "Names": ["/" + project + "-" + service + "-1"], "Image": "img/" + service,
            "State": state, "Status": "Up 3 minutes", "Labels": labels}


class FakeDocker:
    def __init__(self, containers, policies=None):
        self.containers = containers
        self.policies = policies or {}
        self.calls = []

    def list_project(self, project):
        self.calls.append(("list", project))
        # Deliberately ignores the filter, like a broken daemon would: the agent must re-check.
        return list(self.containers)

    def inspect(self, cid):
        return {"State": {"Status": "running", "StartedAt": "2027-01-01T00:00:00Z",
                          "Health": {"Status": "healthy"}, "Pid": 1},
                "RestartCount": 2,
                "Config": {"Env": ["SECRET=nope"]},
                "Mounts": [{"Source": "/srv/private-mount"}],
                "HostConfig": {"RestartPolicy": {"Name": self.policies.get(cid, "unless-stopped")}}}

    def start(self, cid):
        self.calls.append(("start", cid))

    def stop(self, cid):
        self.calls.append(("stop", cid))

    def restart(self, cid):
        self.calls.append(("restart", cid))


def a_id(n):
    return format(n, "x").rjust(12, "a")


class GuardrailTest(unittest.TestCase):
    def setUp(self):
        self.docker = FakeDocker([
            ctr(a_id(1), "hugmesh-wiki-bff-api"),
            ctr(a_id(2), "hugmesh-wiki-bff-api"),
            ctr(a_id(3), "hugmesh-admin-bff-api"),
            ctr(a_id(4), "admin-bff-db-init"),
            ctr(a_id(5), "hugmesh-wiki-bff-api", project="someone-else"),
            ctr(a_id(6), "hugmesh-control-agent"),
            ctr(a_id(7), "hugmesh-tube-bff-api", oneoff=True),
        ], policies={a_id(4): "no"})
        self.agent = A.Agent(self.docker, PROJECT)

    def unit(self, service):
        return next(u for u in self.agent.units()["units"] if u["service"] == service)

    def test_only_own_project_is_listed(self):
        units = self.agent.units()
        self.assertEqual(units["project"], PROJECT)
        self.assertEqual(len(self.unit("hugmesh-wiki-bff-api")["containers"]), 2)
        names = [c["name"] for u in units["units"] for c in u["containers"]]
        self.assertFalse(any(n.startswith("someone-else") for n in names), names)

    def test_other_projects_are_never_touched(self):
        self.agent.act("hugmesh-wiki-bff-api", "restart")
        self.assertEqual([c for c in self.docker.calls if c[0] == "restart"],
                         [("restart", a_id(1)), ("restart", a_id(2))])

    def test_compose_run_one_offs_are_left_out(self):
        self.assertNotIn("hugmesh-tube-bff-api", [u["service"] for u in self.agent.units()["units"]])

    def test_a_one_shot_job_is_listed_but_not_controllable(self):
        job = self.unit("admin-bff-db-init")
        self.assertEqual((job["kind"], job["verbs"]), ("job", []))
        with self.assertRaises(A.DockerError) as e:
            self.agent.act("admin-bff-db-init", "start")
        self.assertEqual(e.exception.status, 409)

    def test_the_console_path_can_restart_but_not_stop(self):
        u = self.unit("hugmesh-admin-bff-api")
        self.assertEqual(u["verbs"], ["start", "restart"])
        with self.assertRaises(A.DockerError) as e:
            self.agent.act("hugmesh-admin-bff-api", "stop")
        self.assertEqual(e.exception.status, 409)
        self.assertNotIn(("stop", a_id(3)), self.docker.calls)

    def test_the_agent_never_controls_itself(self):
        self.assertEqual(self.unit("hugmesh-control-agent")["verbs"], [])
        with self.assertRaises(A.DockerError):
            self.agent.act("hugmesh-control-agent", "restart")

    def test_only_three_verbs(self):
        for verb in ("kill", "remove", "exec", "pull", "create", "pause", "Start", ""):
            with self.assertRaises(A.DockerError) as e:
                self.agent.act("hugmesh-wiki-bff-api", verb)
            self.assertEqual(e.exception.status, 400, verb)
        self.assertEqual([c for c in self.docker.calls if c[0] != "list"], [])

    def test_unknown_or_odd_service_names(self):
        for bad in ("../etc", "a b", "", "X" * 80, "hugmesh-wiki-bff-api/../x"):
            with self.assertRaises(A.DockerError) as e:
                self.agent.act(bad, "start")
            self.assertEqual(e.exception.status, 400, bad)
        with self.assertRaises(A.DockerError) as e:
            self.agent.act("nope", "start")
        self.assertEqual(e.exception.status, 404)

    def test_no_secrets_in_the_listing(self):
        text = json.dumps(self.agent.units())
        for leak in ("SECRET", "/srv/private-mount", "Env", "Mounts", "Labels", "Pid"):
            self.assertNotIn(leak, text)

    def test_container_fields(self):
        c = self.unit("hugmesh-wiki-bff-api")["containers"][0]
        self.assertEqual(set(c), {"name", "image", "state", "status", "health", "startedAt", "restartCount"})
        self.assertEqual((c["health"], c["restartCount"]), ("healthy", 2))

    def test_project_name_is_checked(self):
        with self.assertRaises(ValueError):
            A.Agent(self.docker, "Bad Project")

    def test_docker_client_has_no_generic_call(self):
        public = {n for n in dir(A.DockerClient) if not n.startswith("_")}
        self.assertEqual(public, {"list_project", "inspect", "start", "stop", "restart"})

    def test_container_ids_are_checked(self):
        with self.assertRaises(A.DockerError):
            A.DockerClient("/nonexistent").start("../../images/create")


class FakeDaemon(BaseHTTPRequestHandler):
    """Records what the agent's DockerClient puts on the wire."""
    seen = []

    def log_message(self, *a):
        pass

    def _answer(self, status, body=b""):
        FakeDaemon.seen.append((self.command, self.path))
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/containers/json"):
            self._answer(200, json.dumps([]).encode())
        else:
            self._answer(404, b'{"message":"No such container"}')

    def do_POST(self):
        self._answer(204)


class UnixHTTPServer(HTTPServer):
    address_family = socket.AF_UNIX

    def server_bind(self):
        self.socket.bind(self.server_address)

    def get_request(self):
        req, _ = self.socket.accept()
        return req, ("local", 0)


class WireTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.sock = os.path.join(self.dir, "docker.sock")
        self.srv = UnixHTTPServer(self.sock, FakeDaemon)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        FakeDaemon.seen = []
        self.client = A.DockerClient(self.sock, timeout=5)

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()

    def test_paths_on_the_wire(self):
        cid = "0123456789ab"
        self.client.list_project(PROJECT)
        self.client.start(cid)
        self.client.stop(cid)
        self.client.restart(cid)
        method_paths = [(m, p.split("?")[0]) for m, p in FakeDaemon.seen]
        self.assertEqual(method_paths, [
            ("GET", "/containers/json"),
            ("POST", f"/containers/{cid}/start"),
            ("POST", f"/containers/{cid}/stop"),
            ("POST", f"/containers/{cid}/restart"),
        ])
        self.assertIn("com.docker.compose.project%3Dhugmesh-local", FakeDaemon.seen[0][1])

    def test_docker_errors_carry_the_status(self):
        with self.assertRaises(A.DockerError) as e:
            self.client.inspect("0123456789ab")
        self.assertEqual(e.exception.status, 404)


class HttpApiTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.token = A.mint_token(os.path.join(self.dir, "sub", "token"))
        self.docker = FakeDocker([ctr(a_id(1), "hugmesh-wiki-bff-api"), ctr(a_id(3), "hugmesh-admin-bff-api")])
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), A.make_handler(A.Agent(self.docker, PROJECT), self.token))
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()

    def req(self, method, path, token="good"):
        conn = http.client.HTTPConnection("127.0.0.1", self.srv.server_address[1], timeout=5)
        headers = {}
        if token == "good":
            headers["Authorization"] = "Bearer " + self.token
        elif token:
            headers["Authorization"] = token
        conn.request(method, path, headers=headers)
        r = conn.getresponse()
        body = r.read()
        conn.close()
        return r.status, (json.loads(body) if body else None)

    def test_token_file(self):
        path = os.path.join(self.dir, "sub", "token")
        with open(path) as f:
            self.assertEqual(f.read(), self.token)
        self.assertEqual(os.stat(path).st_mode & 0o777, 0o444)
        self.assertGreaterEqual(len(self.token), 40)

    def test_every_route_needs_the_token(self):
        for token in (None, "Bearer wrong", "Bearer " + self.token + "x", self.token):
            self.assertEqual(self.req("GET", "/v1/units", token)[0], 401, token)
            self.assertEqual(self.req("POST", "/v1/units/hugmesh-wiki-bff-api/stop", token)[0], 401, token)
        self.assertEqual([c for c in self.docker.calls if c[0] != "list"], [])

    def test_health_is_open_and_says_nothing(self):
        self.assertEqual(self.req("GET", "/healthz", None), (200, {"ok": True}))

    def test_list_and_act(self):
        status, body = self.req("GET", "/v1/units")
        self.assertEqual(status, 200)
        self.assertEqual([u["service"] for u in body["units"]], ["hugmesh-admin-bff-api", "hugmesh-wiki-bff-api"])
        self.assertEqual(self.req("POST", "/v1/units/hugmesh-wiki-bff-api/stop"),
                         (200, {"service": "hugmesh-wiki-bff-api", "verb": "stop", "containers": 1}))
        self.assertIn(("stop", a_id(1)), self.docker.calls)

    def test_refusals_are_plain(self):
        self.assertEqual(self.req("POST", "/v1/units/hugmesh-admin-bff-api/stop")[0], 409)
        self.assertEqual(self.req("POST", "/v1/units/hugmesh-wiki-bff-api/kill")[0], 400)
        self.assertEqual(self.req("POST", "/v1/units/nope/start")[0], 404)
        self.assertEqual(self.req("POST", "/v1/containers/create")[0], 404)
        self.assertEqual(self.req("GET", "/v1/units/../../containers/json")[0], 404)
        self.assertEqual(self.req("DELETE", "/v1/units/hugmesh-wiki-bff-api")[0], 405)

    def test_an_unreachable_docker_is_a_502_without_detail(self):
        class Broken(FakeDocker):
            def list_project(self, project):
                raise OSError("connect /var/run/docker.sock: permission denied")
        srv = ThreadingHTTPServer(("127.0.0.1", 0), A.make_handler(A.Agent(Broken([]), PROJECT), self.token))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        try:
            conn = http.client.HTTPConnection("127.0.0.1", srv.server_address[1], timeout=5)
            conn.request("GET", "/v1/units", headers={"Authorization": "Bearer " + self.token})
            r = conn.getresponse()
            body = r.read().decode()
            self.assertEqual(r.status, 502)
            self.assertNotIn("docker.sock", body)
        finally:
            srv.shutdown()
            srv.server_close()


class OwnProjectTest(unittest.TestCase):
    def test_explicit_wins(self):
        os.environ["HUGMESH_COMPOSE_PROJECT"] = "mesh-a"
        try:
            self.assertEqual(A.own_project(None, "whatever"), "mesh-a")
        finally:
            del os.environ["HUGMESH_COMPOSE_PROJECT"]

    def test_read_from_own_container(self):
        class D:
            def inspect(self, cid):
                return {"Config": {"Labels": {A.PROJECT_LABEL: "mesh-b"}}}
        os.environ.pop("HUGMESH_COMPOSE_PROJECT", None)
        self.assertEqual(A.own_project(D(), "0123456789ab"), "mesh-b")
        with self.assertRaises(SystemExit):
            A.own_project(D(), "my-laptop")


if __name__ == "__main__":
    unittest.main()
