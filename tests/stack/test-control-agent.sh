#!/usr/bin/env bash
# Guard for the Docker lane's control agent (hugmesh-generator#1626): the agent's own tests
# (tests/stack/control-agent/test_agent.py), and its wiring in compose.local.yaml: it is the
# only service with the Docker socket, it is reachable only on the internal control network
# that admin-bff shares, and admin-bff reads its token read-only and says it is the compose lane.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
F=0
check() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; F=$((F + 1)); fi; }

if python3 -I -B -m unittest discover -s "${HERE}/control-agent" -p 'test_*.py' > /tmp/control-agent-unit.$$ 2>&1; then
  echo "ok: the agent's unit tests pass ($(grep -Eo 'Ran [0-9]+ tests' /tmp/control-agent-unit.$$))"
else
  cat /tmp/control-agent-unit.$$; echo "FAIL: the agent's unit tests"; F=$((F + 1))
fi
rm -f /tmp/control-agent-unit.$$

python3 - "${HERE}" > /tmp/control-agent-wiring.$$ 2>&1 <<'PY'
import glob, os, sys, yaml
here = sys.argv[1]
fails = []
class Loader(yaml.SafeLoader):
    pass
# compose's own tags (!override, !reset): keep the value, drop the tag.
Loader.add_multi_constructor("!", lambda l, suffix, node: (
    l.construct_mapping(node) if isinstance(node, yaml.MappingNode)
    else l.construct_sequence(node) if isinstance(node, yaml.SequenceNode)
    else l.construct_scalar(node)))
def load(path):
    with open(path) as f:
        return yaml.load(f, Loader=Loader)
def ok(cond, msg):
    print(("ok: " if cond else "FAIL: ") + msg)
    if not cond:
        fails.append(msg)

local = load(os.path.join(here, "compose.local.yaml"))
svc = local["services"]
agent = svc.get("hugmesh-control-agent") or {}
bff = svc.get("hugmesh-admin-bff-api") or {}

def mounts(s):
    return [v if isinstance(v, str) else f"{v.get('source')}:{v.get('target')}" for v in s.get("volumes") or []]

sock_users = []
for path in sorted(glob.glob(os.path.join(here, "compose*.yaml"))):
    doc = load(path) or {}
    for name, s in (doc.get("services") or {}).items():
        if any("docker.sock" in m for m in mounts(s or {})):
            sock_users.append(name)
ok(sock_users == ["hugmesh-control-agent"], f"only the control agent mounts the Docker socket (found {sock_users})")
ok(not agent.get("ports"), "the agent publishes no port")
ok(list(agent.get("networks") or []) == ["control"], "the agent is on the control network only")
ok((local.get("networks") or {}).get("control", {}).get("internal") is True, "the control network is internal")
on_control = sorted(n for n, s in svc.items() if "control" in (s.get("networks") or []))
ok(on_control == ["hugmesh-admin-bff-api", "hugmesh-control-agent"], f"only admin-bff shares the control network (found {on_control})")
ok("control-agent-token:/run/hugmesh-control:ro" in mounts(bff), "admin-bff mounts the token read-only")
others = sorted(n for n, s in svc.items() if n not in ("hugmesh-admin-bff-api", "hugmesh-control-agent")
                and any(m.startswith("control-agent-token:") for m in mounts(s)))
ok(others == [], f"no other service mounts the token ({others})")
env = bff.get("environment") or {}
ok(env.get("APP_CONTROL_LANE") == "compose", "admin-bff declares the compose lane")
ok(env.get("APP_CONTROL_COMPOSE_AGENT_URL") == "http://hugmesh-control-agent:8099", "admin-bff is pointed at the agent")
ok(env.get("APP_CONTROL_COMPOSE_TOKEN_FILE") == "/run/hugmesh-control/token", "admin-bff reads the token from the mounted file")
ok(agent.get("read_only") is True and agent.get("cap_drop") == ["ALL"], "the agent runs read-only with no capabilities")
ok("build" not in agent and str(agent.get("image", "")).startswith("python:"), "the agent runs a stock image, nothing is built")
ok(agent.get("command") == ["python3", "-I", "/opt/hugmesh-control-agent/agent.py"], "the agent runs its script isolated (-I)")
ok("./control-agent/agent.py:/opt/hugmesh-control-agent/agent.py:ro" in mounts(agent), "the script is mounted read-only")
sys.exit(1 if fails else 0)
PY
rc=$?
cat /tmp/control-agent-wiring.$$; rm -f /tmp/control-agent-wiring.$$
[ "${rc}" -eq 0 ] || F=$((F + 1))

check "nothing is built for the agent: a stock image runs the mounted script" "[ ! -e '${HERE}/control-agent/Dockerfile' ]"
echo "${F} failure(s)"
[ "${F}" -eq 0 ]
