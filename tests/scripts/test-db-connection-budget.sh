#!/usr/bin/env bash
# =============================================================================
# test-db-connection-budget.sh — a service whose pods each hold a database
# connection pool must fit its database role's CONNECTION LIMIT at its LARGEST
# replica count, INCLUDING the extra pods a rolling update adds, and every
# database must have room for all of its roles at once.
#
# WHAT HAPPENED (hugmesh-generator#663; measured on the kind cluster
# hugmesh-local, 2026-09-30). The persona sign-in answered "Sign-in failed:
# Internal Server Error". hugmesh-user-bff-api logged
#     500 Server Error for HTTP POST "/bff/login"
#     caused by 500 Internal Server Error from POST .../bff/internal/accounts/ensure
# and hugmesh-admin-bff-api logged, for that very request,
#     DataAccessResourceFailureException: Failed to obtain R2DBC Connection
# while admin-bff-db logged FATAL: too many connections for role "adminbff_app".
# The numbers:
#     CONNECTION LIMIT of the app role   = 20   (initdb/10-roles.sh)
#     max_connections                    = 60   (entrypoint: -c max_connections=60)
#     r2dbc pool per replica             = 10   (nothing configured it; the
#                                                Spring Boot 4.0.7 / r2dbc-pool
#                                                default is initial-size 10 and
#                                                max-size 10)
#     HorizontalPodAutoscaler            = min 2, max 6   (hpa.yaml)
#     6 replicas x 10 = 60 > 20 (role)  and  > 57 (max_connections - 3 reserved)
# The first two pods took the whole budget of 20, and every pod that started
# after them failed every request routed to it, sign-in included. At the
# autoscaler's minimum, 2 x 10 = 20 = 20: it held with ZERO margin, which is why
# nothing failed until the metrics API answered (the surviving logs show no earlier
# rescale; metrics-server had been installed on 2026-09-24) and both autoscalers
# went 2 -> 3 -> 6 within a minute, on a memory target read against a 256Mi
# request that the JVM exceeds at idle. The pools shed idle connections after a while, so the failure
# also clears by itself some hours after a restart, which is what made it look
# like a flaky cluster.
#
# WHY THE ROLLING UPDATE IS PART OF THE SUM. A Deployment without a strategy
# uses Kubernetes' default rolling update, maxSurge 25 % (rounded UP) and
# maxUnavailable 25 % (rounded down): at 6 replicas a rollout runs up to 8 pods
# at once, and every ArgoCD sync that changes a BFF is such a rollout. Offline
# reproduction with the real Spring Boot pool against a limit-20 role (see
# #663): at max-size 3, six saturated pods hold 18 and the two surge pods get one
# connection each and fail 44 of 66 requests; at max-size 2, eight saturated
# pods hold 16, nothing is refused and nothing fails.
#
# WHAT THIS PINS, offline, over specs/cluster/manifests (no cluster, no network):
#   For every Deployment whose container carries SPRING_R2DBC_URL +
#   SPRING_R2DBC_USERNAME:
#     (1) the role named by SPRING_R2DBC_USERNAME is created once, with an
#         explicit CONNECTION LIMIT, in the initdb of the database the URL's host
#         names (manifests/<db>/initdb/*); the limit in force is the LAST
#         CREATE/ALTER ROLE ... CONNECTION LIMIT in the order Postgres runs the
#         scripts (file name, then position), so a later ALTER ROLE counts; a
#         role without a limit is FAIL (the budget would be unbounded and this
#         test could not reason about it); an r2dbc:pool: URL is FAIL (its pool
#         sizes live in the URL, not in the variables below, and the PR #683
#         review found the image refuses the URL plus the variables at start-up);
#     (2) that database's entrypoint sets -c max_connections=N; missing is FAIL;
#     (3) replicas_max = the LARGEST of the maxReplicas of the
#         HorizontalPodAutoscaler and the maxReplicaCount of every KEDA
#         ScaledObject (KEDA's default 100 when it names none) whose
#         scaleTargetRef names the Deployment, else the Deployment's
#         spec.replicas, else 1 — and every HorizontalPodAutoscaler under
#         manifests must name a Deployment that exists there, or a typo in a
#         scaleTargetRef would silently drop a service to the "1 replica" branch
#         and pass;
#     (4) surge = the Deployment's rolling-update maxSurge at replicas_max
#         (an integer, or a percentage rounded UP; Kubernetes' default is 25 %
#         when the Deployment names none; strategy Recreate adds none; any other
#         spelling is FAIL);
#     (5) pool_max = SPRING_R2DBC_POOL_MAX_SIZE from the container env; leaving
#         it unset is FAIL (the Spring Boot 4.0.7 default of 10, measured on
#         2026-09-30, is an ASSUMPTION this test cannot re-check, so a Boot
#         upgrade that moved it would pass unseen);
#     (6) pool_initial = SPRING_R2DBC_POOL_INITIAL_SIZE, likewise required;
#         pool_initial <= pool_max, or r2dbc-pool refuses to build the pool and
#         the pod never becomes ready;
#     (7) (replicas_max + surge) x pool_max <= rolconnlimit   (per Deployment),
#         and the sum of (7)'s left side over every Deployment that logs in as
#         the same role <= rolconnlimit                         (per role)
#     (8) sum(rolconnlimit of every role a Deployment uses) + superuser reserved
#         (3, Postgres' default) <= max_connections                 (per database)
#   Zero candidate Deployments is FAIL: a census that finds nothing has lost the
#   tree, not proved it clean.
#
# FIXTURE BATTERY (#684): after the real tree, the file builds one small tree per
# gap the PR #683 reviews found (a later ALTER ROLE, two Deployments on one role,
# a KEDA ScaledObject with or without the plain HPA, an r2dbc:pool: URL, a pool
# left to the Boot default) and asserts each is red, beside green controls. The
# version of this file before #684 was green on all ten red cases.
#
# KNOWN GAPS (changes this test cannot catch): a Deployment that reaches its
# database role under another variable name than SPRING_R2DBC_URL +
# SPRING_R2DBC_USERNAME is not a candidate and is skipped silently (only "no
# candidates at all" is a FAIL); a role limit set outside initdb (by hand, by a
# migration, by an operator) is not read; an HPA, ScaledObject, replica count,
# strategy or environment supplied by a kustomize overlay or a Helm chart
# outside specs/cluster/manifests/<dir>/*.yaml is not read; and live replica
# counts (a hand scale, a Studio scale) are not manifests.
#
# OUT OF SCOPE, and why: pods that terminate slowly keep their connections for
# a moment while their replacements start (this sum assumes they let go before
# the surge is used up); the gateway Helm chart (charts/hugmesh-gateway) has its
# own route-access pool and no Spring R2DBC variables to read; and the compose
# stack (tests/stack) runs one instance of everything with no role limits.
#
# NEGATIVE CONTROL: BUDGET_ROOT=<tree> runs the same analyser over another
# checkout. On origin/main 7fb39ee2 (before the pool env landed) this file is
# RED on all seven BFF Deployments: (6 + 2) x 10 = 80 > 20. The mutation battery
# in the pull request breaks each side of the inequality and sees RED.
#
# Needs bash + python3 + PyYAML (the debian shell-suites job installs and
# preflights PyYAML; the alpine job has py3-yaml).
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${BUDGET_ROOT:-$(cd "${HERE}/../.." && pwd)}"

command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 not available"; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "  FAIL PyYAML is required (pip install pyyaml / apk add py3-yaml)"; exit 2; }
[ -d "${REPO}/specs/cluster/manifests" ] || { echo "  FAIL ${REPO}/specs/cluster/manifests is not a directory"; exit 2; }

# analyse ROOT — the census and the inequalities over ROOT/specs/cluster/manifests.
# Prints PASS/FAIL lines and "N passed / M failed"; exit 1 on any FAIL.
analyse() {
REPO="$1" python3 - <<'PY'
import math, os, re, sys, glob
import yaml

REPO = os.environ["REPO"]
MAN = os.path.join(REPO, "specs", "cluster", "manifests")
DEFAULT_POOL_MAX = 10       # r2dbc-pool default when spring.r2dbc.pool.max-size is absent
DEFAULT_POOL_INITIAL = 10   # r2dbc-pool default when spring.r2dbc.pool.initial-size is absent
SUPERUSER_RESERVED = 3      # Postgres default superuser_reserved_connections

P = F = 0
def ok(m):
    global P; P += 1; print("  PASS " + m)
def bad(m):
    global F; F += 1; print("  FAIL " + m)

def load_all(path):
    with open(path) as fh:
        try:
            return [d for d in yaml.safe_load_all(fh) if isinstance(d, dict)]
        except yaml.YAMLError as e:
            bad("%s: not parseable YAML: %s" % (os.path.relpath(path, REPO), e)); return []

deployments = []   # (path, doc)
hpas = []          # (path, doc)
scaledobjects = [] # (path, doc) KEDA ScaledObjects (autoscaling-latency/ and anywhere else)
for path in sorted(glob.glob(os.path.join(MAN, "*", "*.yaml"))):
    for doc in load_all(path):
        k = doc.get("kind")
        if k == "Deployment":
            deployments.append((path, doc))
        elif k == "HorizontalPodAutoscaler":
            hpas.append((path, doc))
        elif k == "ScaledObject":
            scaledobjects.append((path, doc))

KEDA_DEFAULT_MAX = 100      # KEDA's maxReplicaCount when a ScaledObject names none

def env_value(container, name):
    for e in container.get("env") or []:
        if e.get("name") == name:
            return e.get("value")
    return None

def rollout_surge(spec, replicas, label):
    """Extra pods a rolling update may run on top of `replicas` (None = unreadable)."""
    strat = spec.get("strategy") or {}
    if strat.get("type") == "Recreate":
        return 0, "strategy Recreate"
    ms = (strat.get("rollingUpdate") or {}).get("maxSurge")
    if ms is None:
        ms, how = "25%", "Kubernetes default maxSurge 25%"
    else:
        how = "maxSurge %s" % ms
    if isinstance(ms, bool):
        bad("%s: maxSurge %r is not an integer or a percentage" % (label, ms)); return None, how
    if isinstance(ms, int):
        if ms < 0:
            bad("%s: maxSurge %d is negative" % (label, ms)); return None, how
        return ms, how
    m = re.fullmatch(r"(\d+)%", str(ms).strip())
    if not m:
        bad("%s: maxSurge %r is not an integer or a percentage" % (label, ms)); return None, how
    return math.ceil(replicas * int(m.group(1)) / 100.0), how

def hpa_max_for(dep_name, dep_ns):
    hits = []
    for path, h in hpas:
        ref = (h.get("spec") or {}).get("scaleTargetRef") or {}
        ns = (h.get("metadata") or {}).get("namespace")
        if ref.get("kind") == "Deployment" and ref.get("name") == dep_name and (ns is None or dep_ns is None or ns == dep_ns):
            hits.append((path, (h.get("spec") or {}).get("maxReplicas")))
    return hits

def keda_max_for(dep_name, dep_ns):
    """maxReplicaCount of every KEDA ScaledObject that scales the Deployment (gap 3 of
    #684). KEDA compiles a ScaledObject into an HPA of its own at run time, so the
    manifest's hpa.yaml is not the only ceiling: following autoscaling-latency's
    README (delete the plain HPA) must not drop the service to "1 replica"."""
    hits = []
    for path, so in scaledobjects:
        ref = (so.get("spec") or {}).get("scaleTargetRef") or {}
        ns = (so.get("metadata") or {}).get("namespace")
        if (ref.get("kind") or "Deployment") == "Deployment" and ref.get("name") == dep_name \
                and (ns is None or dep_ns is None or ns == dep_ns):
            mx = (so.get("spec") or {}).get("maxReplicaCount", KEDA_DEFAULT_MAX)
            hits.append((path, mx))
    return hits

_ROLE_STMT = r"(CREATE|ALTER)\s+(?:ROLE|USER)\s+(?:IF\s+EXISTS\s+)?\"?%s\"?(?![\w$])([^;]*);"

def role_limit(db_dir, role):
    """The role's CONNECTION LIMIT after the db's initdb scripts have run.

    Returns (creates, limit, source): ``creates`` lists every CREATE ROLE/USER of
    the role as (file, limit-or-None); ``limit`` is the CONNECTION LIMIT in force
    once every script has run, in the order Postgres runs them (file name order,
    then position in the file), so a later ``ALTER ROLE ... CONNECTION LIMIT`` wins
    over the CREATE (gap 1 of #684); ``source`` names the statement that set it.
    A statement that names no CONNECTION LIMIT leaves the limit as it was."""
    creates, limit, source = [], None, None
    for sh in sorted(glob.glob(os.path.join(db_dir, "initdb", "*"))):
        try:
            text = open(sh, errors="replace").read()
        except OSError:
            continue
        rel = os.path.relpath(sh, REPO)
        for m in re.finditer(_ROLE_STMT % re.escape(role), text, re.IGNORECASE):
            verb = m.group(1).upper()
            lim = re.search(r"CONNECTION\s+LIMIT\s+(-?\d+)", m.group(2), re.IGNORECASE)
            value = int(lim.group(1)) if lim else None
            if verb == "CREATE":
                creates.append((rel, value))
            if value is not None:
                limit = value
                line = text.count("\n", 0, m.start()) + 1
                source = "%s:%d (%s ROLE)" % (rel, line, verb)
    return creates, limit, source

def db_max_connections(db_dir):
    found = []
    for f in sorted(glob.glob(os.path.join(db_dir, "**", "*"), recursive=True)):
        if not os.path.isfile(f):
            continue
        try:
            text = open(f, errors="replace").read()
        except OSError:
            continue
        for m in re.finditer(r"max_connections=(\d+)", text):
            found.append((os.path.relpath(f, REPO), int(m.group(1))))
    return found

per_db = {}   # db_dir -> list of (dep, role, limit)
per_role = {} # (db host, role) -> {"limit": N, "users": [(deployment label, peak connections)]}
candidates = 0
for path, dep in deployments:
    meta = dep.get("metadata") or {}
    dep_name = meta.get("name"); dep_ns = meta.get("namespace")
    spec = dep.get("spec") or {}
    tspec = ((spec.get("template") or {}).get("spec") or {})
    for c in tspec.get("containers") or []:
        url = env_value(c, "SPRING_R2DBC_URL"); role = env_value(c, "SPRING_R2DBC_USERNAME")
        if not url or not role:
            continue
        candidates += 1
        label = "%s (%s)" % (dep_name, os.path.relpath(path, REPO))
        m = re.match(r"r2dbc:(pool:)?postgresql://(?:[^@/]*@)?([^:/?]+)", url)
        if not m:
            bad("%s: SPRING_R2DBC_URL %r is not a postgresql R2DBC URL this test understands" % (label, url)); continue
        # Gap 4 of #684: an r2dbc:pool: URL builds its pool from the URL's own options,
        # and Spring Boot does not apply spring.r2dbc.pool.* to it; the PR #683 review
        # found the image refuses to start with both. Either way this test would read
        # sizes the pod does not use, so the combination is refused here, offline.
        if m.group(1):
            set_env = [n for n in ("SPRING_R2DBC_POOL_MAX_SIZE", "SPRING_R2DBC_POOL_INITIAL_SIZE")
                       if env_value(c, n) is not None]
            if set_env:
                bad("%s: SPRING_R2DBC_URL is an r2dbc:pool: URL AND the container sets %s: the URL builds its own pool, so the variables are not the pool the pod runs (the image refuses this pair at start-up). Use r2dbc:postgresql:// with the variables." % (label, ", ".join(set_env))); continue
            bad("%s: SPRING_R2DBC_URL is an r2dbc:pool: URL: its pool sizes live in the URL, which this test does not read. Use r2dbc:postgresql:// with SPRING_R2DBC_POOL_MAX_SIZE / _INITIAL_SIZE." % label); continue
        m = re.match(r"r2dbc:postgresql://(?:[^@/]*@)?([^:/?]+)", url)
        host = m.group(1).split(".")[0]
        db_dir = os.path.join(MAN, host)
        # An optional app may keep its database (db.yaml + initdb/) in its own directory.
        own = os.path.dirname(path)
        if not os.path.isdir(db_dir) and os.path.isfile(os.path.join(own, "db.yaml")) \
                and re.search(r"(?m)^  name: %s$" % re.escape(host), open(os.path.join(own, "db.yaml")).read()):
            db_dir = own
        if not os.path.isdir(db_dir):
            bad("%s: database host %r has no manifests/%s directory to read limits from" % (label, host, host)); continue

        creates, lim, lim_file = role_limit(db_dir, role)
        if not creates:
            bad("%s: role %r is not created by manifests/%s/initdb (no CREATE ROLE line)" % (label, role, host)); continue
        if len(creates) > 1:
            bad("%s: role %r is created %d times under manifests/%s/initdb: %s" % (label, role, len(creates), host, creates)); continue
        if lim is None or lim < 0:
            bad("%s: role %r in %s has no CONNECTION LIMIT (unbounded: the budget cannot be reasoned about)" % (label, role, lim_file or creates[0][0])); continue

        mcs = db_max_connections(db_dir)
        if not mcs:
            bad("%s: manifests/%s sets no max_connections= anywhere (the database budget is unknown)" % (label, host)); continue
        max_conn = min(v for _, v in mcs)

        hpa_hits = hpa_max_for(dep_name, dep_ns)
        if len(hpa_hits) > 1:
            bad("%s: %d HorizontalPodAutoscalers target it: %s" % (label, len(hpa_hits), hpa_hits)); continue
        keda_hits = keda_max_for(dep_name, dep_ns)
        sources = [("HPA %s maxReplicas" % os.path.relpath(f, REPO), v) for f, v in hpa_hits] + \
                  [("KEDA ScaledObject %s maxReplicaCount" % os.path.relpath(f, REPO), v) for f, v in keda_hits]
        if any(not isinstance(v, int) or isinstance(v, bool) for _, v in sources):
            bad("%s: an autoscaler has no integer ceiling: %s" % (label, sources)); continue
        if sources:
            # The LARGEST ceiling: whichever autoscaler ends up owning the Deployment
            # (KEDA's own HPA, or the plain one), the budget must hold at its top.
            src, replicas_max = max(sources, key=lambda sv: sv[1])
        else:
            replicas_max = spec.get("replicas", 1)
            if replicas_max is None: replicas_max = 1
            src = "spec.replicas"

        raw_max = env_value(c, "SPRING_R2DBC_POOL_MAX_SIZE")
        raw_init = env_value(c, "SPRING_R2DBC_POOL_INITIAL_SIZE")
        try:
            pool_max = int(raw_max) if raw_max is not None else DEFAULT_POOL_MAX
            pool_init = int(raw_init) if raw_init is not None else DEFAULT_POOL_INITIAL
        except ValueError:
            bad("%s: SPRING_R2DBC_POOL_*_SIZE is not an integer (max=%r initial=%r)" % (label, raw_max, raw_init)); continue
        pool_src = "env" if raw_max is not None else "r2dbc-pool DEFAULT (no SPRING_R2DBC_POOL_MAX_SIZE)"
        # Gap 5 of #684: the default of 10 is a Spring Boot fact this test cannot
        # re-check, so a Boot upgrade that raised it would pass here unseen. Every
        # candidate names its pool explicitly instead.
        if raw_max is None or raw_init is None:
            bad("%s: the container leaves %s unset, so its pool size is Spring Boot's default, which a Boot upgrade can change unseen; set both explicitly" % (label, " and ".join(n for n, v in (("SPRING_R2DBC_POOL_MAX_SIZE", raw_max), ("SPRING_R2DBC_POOL_INITIAL_SIZE", raw_init)) if v is None)))

        if pool_init > pool_max:
            bad("%s: SPRING_R2DBC_POOL_INITIAL_SIZE %d > SPRING_R2DBC_POOL_MAX_SIZE %d: r2dbc-pool refuses to build the pool" % (label, pool_init, pool_max))
        else:
            ok("%s: pool initial %d <= max %d" % (label, pool_init, pool_max))

        surge, surge_how = rollout_surge(spec, replicas_max, label)
        if surge is None:
            continue
        pods = replicas_max + surge
        need = pods * pool_max
        if need <= lim:
            ok("%s: (%d replicas (%s) + %d rollout surge (%s)) = %d pods x pool %d (%s) = %d <= CONNECTION LIMIT %d for role %s" % (label, replicas_max, src, surge, surge_how, pods, pool_max, pool_src, need, lim, role))
        else:
            bad("%s: (%d replicas (%s) + %d rollout surge (%s)) = %d pods x pool %d (%s) = %d > CONNECTION LIMIT %d for role %s (%s): pods beyond the budget fail every query" % (label, replicas_max, src, surge, surge_how, pods, pool_max, pool_src, need, lim, role, lim_file))

        per_db.setdefault(host, {"max_conn": max_conn, "mc_src": mcs, "roles": {}})
        per_db[host]["roles"][role] = lim
        per_role.setdefault((host, role), {"limit": lim, "users": []})["users"].append((label, need))

if candidates == 0:
    bad("no Deployment under specs/cluster/manifests carries SPRING_R2DBC_URL + SPRING_R2DBC_USERNAME: the census found nothing (tree moved?)")

# Every HPA must point at a Deployment the census can see: a scaleTargetRef that
# names nothing would make the (3) fallback read "1 replica" for a service that
# is in fact autoscaled, and pass.
dep_names = set()
for path, dep in deployments:
    meta = dep.get("metadata") or {}
    dep_names.add((meta.get("namespace"), meta.get("name")))
for path, h in hpas:
    ref = (h.get("spec") or {}).get("scaleTargetRef") or {}
    if ref.get("kind") != "Deployment":
        continue
    ns = (h.get("metadata") or {}).get("namespace")
    if any(n == ref.get("name") and (ns is None or dns is None or ns == dns) for dns, n in dep_names):
        ok("HPA %s targets Deployment %s, which exists under manifests" % (os.path.relpath(path, REPO), ref.get("name")))
    else:
        bad("HPA %s targets Deployment %r, which no manifest under specs/cluster/manifests defines (typo? the budget for that service would fall back to 1 replica)" % (os.path.relpath(path, REPO), ref.get("name")))

# Gap 2 of #684: two Deployments that log in as the SAME role share its CONNECTION
# LIMIT, so each can pass (7) while together they exceed it. Their peaks are summed:
# both may roll out, or sit at their ceilings, at once.
for (host, role) in sorted(per_role):
    r = per_role[(host, role)]
    if len(r["users"]) < 2:
        continue
    total = sum(n for _, n in r["users"])
    shares = " + ".join("%d (%s)" % (n, l.split(" ")[0]) for l, n in r["users"])
    if total <= r["limit"]:
        ok("role %s on %s is shared by %d Deployments: %s = %d <= CONNECTION LIMIT %d" % (role, host, len(r["users"]), shares, total, r["limit"]))
    else:
        bad("role %s on %s is shared by %d Deployments: %s = %d > CONNECTION LIMIT %d: each fits alone, together they do not" % (role, host, len(r["users"]), shares, total, r["limit"]))

for host in sorted(per_db):
    d = per_db[host]
    total = sum(d["roles"].values()) + SUPERUSER_RESERVED
    if total <= d["max_conn"]:
        ok("database %s: role limits %s + %d reserved = %d <= max_connections %d" % (host, d["roles"], SUPERUSER_RESERVED, total, d["max_conn"]))
    else:
        bad("database %s: role limits %s + %d reserved = %d > max_connections %d (%s)" % (host, d["roles"], SUPERUSER_RESERVED, total, d["max_conn"], d["mc_src"]))

print("\n%d passed / %d failed" % (P, F))
sys.exit(1 if F else 0)
PY
}

# A tree given by BUDGET_ROOT is analysed alone (the negative control above).
if [ -n "${BUDGET_ROOT:-}" ]; then
  analyse "${REPO}"
  exit $?
fi

echo "== the real tree: ${REPO}/specs/cluster/manifests"
analyse "${REPO}"
real_rc=$?

# =============================================================================
# FIXTURE BATTERY (hugmesh-generator#684): one small tree per gap the PR #683
# reviews found. The base tree is green; each mutation must turn it red, and each
# control beside it must stay green, so a check that stops biting, or starts
# refusing everything, is a named failure here.
# =============================================================================
work="$(mktemp -d "${TMPDIR:-/tmp}/db-budget-fixtures.XXXXXX")"
trap 'rm -rf "${work}"' EXIT
fx_pass=0; fx_fail=0

# base DIR — one database (limit 20, max_connections 60) and one BFF at
# (6 HPA + 2 surge) x pool 2 = 16 <= 20.
base() {
  local m="$1/specs/cluster/manifests"
  mkdir -p "$m/app-db/initdb" "$m/app-bff"
  cat > "$m/app-db/initdb/10-roles.sh" <<'SH'
psql <<SQL
CREATE ROLE app_app LOGIN PASSWORD 'x' CONNECTION LIMIT 20;
SQL
SH
  cat > "$m/app-db/deployment.yaml" <<'Y'
apiVersion: apps/v1
kind: Deployment
metadata: {name: app-db, namespace: hb}
spec:
  template:
    spec:
      containers:
        - name: db
          args: ["-c", "max_connections=60"]
Y
  bff "$m/app-bff/deployment.yaml" app-bff 2 1 "r2dbc:postgresql://app-db.hb.svc:5432/app"
  cat > "$m/app-bff/hpa.yaml" <<'Y'
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: app-bff, namespace: hb}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: app-bff}
  minReplicas: 2
  maxReplicas: 6
Y
}

# bff FILE NAME POOL_MAX POOL_INITIAL URL [REPLICAS] — a Deployment logging in as
# app_app; an empty POOL_MAX / POOL_INITIAL leaves that variable out.
bff() {
  {
    printf 'apiVersion: apps/v1\nkind: Deployment\nmetadata: {name: %s, namespace: hb}\nspec:\n' "$2"
    [ -n "${6:-}" ] && printf '  replicas: %s\n' "$6"
    printf '  template:\n    spec:\n      containers:\n        - name: app\n          env:\n'
    printf '            - {name: SPRING_R2DBC_URL, value: "%s"}\n' "$5"
    printf '            - {name: SPRING_R2DBC_USERNAME, value: app_app}\n'
    [ -n "$3" ] && printf '            - {name: SPRING_R2DBC_POOL_MAX_SIZE, value: "%s"}\n' "$3"
    [ -n "$4" ] && printf '            - {name: SPRING_R2DBC_POOL_INITIAL_SIZE, value: "%s"}\n' "$4"
  } > "$1"
}

# scaledobject FILE MAX — a KEDA ScaledObject on app-bff; an empty MAX leaves
# maxReplicaCount out (KEDA's default, 100).
scaledobject() {
  mkdir -p "$(dirname "$1")"
  {
    printf 'apiVersion: keda.sh/v1alpha1\nkind: ScaledObject\nmetadata: {name: app-bff-latency, namespace: hb}\nspec:\n'
    printf '  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: app-bff}\n  minReplicaCount: 2\n'
    [ -n "$2" ] && printf '  maxReplicaCount: %s\n' "$2"
  } > "$1"
}

# expect WANT(green|red) LABEL GREP — build a fresh base tree, let the caller's
# `mutate` function change it, analyse it; a red case must also print GREP.
expect() {
  local want="$1" label="$2" grep_for="${3:-}" t out rc
  t="$(mktemp -d "${work}/t.XXXXXX")"
  base "$t"; mutate "$t/specs/cluster/manifests"
  out="$(analyse "$t" 2>&1)"; rc=$?
  if [ "$want" = green ] && [ "$rc" = 0 ]; then
    fx_pass=$((fx_pass + 1)); echo "  PASS fixture green: ${label}"
  elif [ "$want" = red ] && [ "$rc" != 0 ] && { [ -z "$grep_for" ] || grep -q -- "$grep_for" <<<"$out"; }; then
    fx_pass=$((fx_pass + 1)); echo "  PASS fixture red: ${label}"
  else
    fx_fail=$((fx_fail + 1)); echo "  FAIL fixture ${label}: wanted ${want}, analyser rc ${rc}"
    sed 's/^/      /' <<<"$out" | grep -E "FAIL|passed" | head -6
  fi
}

echo
echo "== fixture battery"
mutate() { :; }
expect green "the base tree (16 <= 20)"

# Gap 1: a later ALTER ROLE ... CONNECTION LIMIT is the limit in force.
mutate() { printf 'psql -c "ALTER ROLE app_app CONNECTION LIMIT 10;"\n' > "$1/app-db/initdb/20-tighten.sh"; }
expect red "a later ALTER ROLE lowers the limit to 10 (16 > 10)" "CONNECTION LIMIT 10"
mutate() { printf 'psql -c "ALTER ROLE app_app WITH CONNECTION LIMIT 30;"\n' > "$1/app-db/initdb/20-loosen.sh"; }
expect green "a later ALTER ROLE raising it to 30 is read too"
mutate() { printf 'psql -c "ALTER ROLE app_app CONNECTION LIMIT 10;"\n' > "$1/app-db/initdb/05-early.sh"; }
expect green "an ALTER that runs BEFORE the CREATE is overridden by it (file order)"
mutate() { printf 'psql -c "ALTER ROLE app_app CONNECTION LIMIT -1;"\n' > "$1/app-db/initdb/20-unbound.sh"; }
expect red "a later ALTER ROLE ... CONNECTION LIMIT -1 unbounds it" "no CONNECTION LIMIT"

# Gap 2: two Deployments on one role are summed.
mutate() { bff "$1/app-bff/worker.yaml" app-worker 2 1 "r2dbc:postgresql://app-db.hb.svc:5432/app" 2; }
expect red "a second Deployment on the same role: 16 + 6 = 22 > 20, each fits alone" "together they do not"
mutate() { bff "$1/app-bff/worker.yaml" app-worker 1 1 "r2dbc:postgresql://app-db.hb.svc:5432/app" 1; }
expect green "a second Deployment that fits the remainder: 16 + 2 = 18 <= 20"

# Gap 3: a KEDA ScaledObject is a replica source, with or without the plain HPA.
mutate() { rm "$1/app-bff/hpa.yaml"; scaledobject "$1/autoscaling-latency/app-bff-scaledobject.yaml" 10; }
expect red "the HPA deleted, KEDA scales to 10: (10 + 3) x 2 = 26 > 20" "KEDA ScaledObject"
mutate() { scaledobject "$1/autoscaling-latency/app-bff-scaledobject.yaml" 10; }
expect red "KEDA beside the HPA with a higher ceiling: the larger one counts" "KEDA ScaledObject"
mutate() { rm "$1/app-bff/hpa.yaml"; scaledobject "$1/autoscaling-latency/app-bff-scaledobject.yaml" ""; }
expect red "a ScaledObject with no maxReplicaCount is KEDA's 100, not 1" "maxReplicaCount"
mutate() { rm "$1/app-bff/hpa.yaml"; scaledobject "$1/autoscaling-latency/app-bff-scaledobject.yaml" 6; }
expect green "the HPA replaced by a ScaledObject with the same ceiling of 6"

# Gap 4: an r2dbc:pool: URL is refused, with or without the variables.
mutate() { bff "$1/app-bff/deployment.yaml" app-bff 2 1 "r2dbc:pool:postgresql://app-db.hb.svc:5432/app"; }
expect red "an r2dbc:pool: URL plus the pool variables" "r2dbc:pool: URL AND"
mutate() { bff "$1/app-bff/deployment.yaml" app-bff "" "" "r2dbc:pool:postgresql://app-db.hb.svc:5432/app?maxSize=2"; }
expect red "an r2dbc:pool: URL alone (its sizes are in the URL, unread)" "r2dbc:pool: URL"

# Gap 5: the pool sizes must be named, never the Boot default.
mutate() { bff "$1/app-bff/deployment.yaml" app-bff "" "" "r2dbc:postgresql://app-db.hb.svc:5432/app" 1; rm "$1/app-bff/hpa.yaml"; }
expect red "no pool variables at all, even where the default would fit" "SPRING_R2DBC_POOL_MAX_SIZE and SPRING_R2DBC_POOL_INITIAL_SIZE unset"
mutate() { bff "$1/app-bff/deployment.yaml" app-bff 2 "" "r2dbc:postgresql://app-db.hb.svc:5432/app"; }
expect red "the max named but the initial size left to the default" "SPRING_R2DBC_POOL_INITIAL_SIZE unset"

echo
echo "fixture battery: ${fx_pass} passed / ${fx_fail} failed"
[ "${real_rc}" = 0 ] && [ "${fx_fail}" = 0 ]
