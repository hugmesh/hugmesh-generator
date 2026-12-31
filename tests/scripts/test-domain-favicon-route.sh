#!/usr/bin/env bash
# test-domain-favicon-route.sh — /favicon.ico and /apple-touch-icon.png reach
# admin-bff's public per-domain icon, with the browser's host, on every fe-gateway
# route table (hugmesh-generator#1587, phase 2).
#
# admin-bff serves a domain's own icon at GET /bff/public/favicon.ico and
# GET /bff/public/apple-touch-icon.png, chosen by the request's host, and the
# platform default for any other host. Every UI keeps its plain
# <link rel="icon" href="/favicon.ico">, so the fe gateway must send the two root
# files there instead of to the host shell's static file.
#
# For each table (compose fe, cluster fe spec, and the per-brand fe template with
# its placeholders filled in) Spring Cloud Gateway's matching is SIMULATED:
# first match wins over the ordered list, Ant `*`/`**` paths, Host, Header and
# Method predicates. For each icon path, on the apex, on a brand domain and on a
# <name>.<domain> vanity host, with and without Accept: text/html, the winning
# route must:
#
#   1. target admin-bff (never the host shell, never federation's vanity resolve);
#   2. carry PreserveHostHeader. Without it Spring Cloud Gateway sends admin-bff
#      its own service name as Host, and it writes X-Forwarded-Host only where
#      trusted-proxies is set (the per-brand template sets none), so every domain
#      would get the default icon;
#   3. SetPath to the matching admin-bff public path.
#
# The theme saved for a domain (/bff/public/theme.css, linked by the shell and the sign-in
# page) is chosen by the host too, so its route is held to rules 1 and 2, on the superadmin
# gateway as well: it serves the same two pages.
#
# It also checks the access side: both paths are PUBLIC fe rows in the cluster
# route-access seed, and both are reserved labels (a vanity handle may not take
# them).
#
# The gateway-side half (the shell floor permit, the baked seed row, and a test
# through real routing that admin-bff sees the browser's Host) is in
# hugmesh-gateway's DomainFaviconRouteSpringBootTest.
#
# Offline: reads files only.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${DOMAIN_FAVICON_ROOT:-$(cd "${HERE}/../.." && pwd)}"

python3 - "$ROOT" <<'PY'
import re
import sys

try:
    import yaml
except Exception as e:  # pragma: no cover
    print(f"FATAL: PyYAML is required ({e}).", file=sys.stderr)
    sys.exit(2)

root = sys.argv[1]
COMPOSE_FE = f"{root}/tests/stack/gateway-routes/fe/application-routes.yml"
CLUSTER_FE = f"{root}/specs/cluster/apps/20-gateway-fe.yaml"
TEMPLATE_FE = f"{root}/templates/apps/20-gateway-fe.yaml.hbs"
CLUSTER_SA = f"{root}/specs/cluster/apps/22-gateway-superadmin.yaml"
TEMPLATE_SA = f"{root}/templates/apps/22-gateway-superadmin.yaml.hbs"
SCHEMA = f"{root}/specs/cluster/manifests/route-access/initdb/20-schema.sql"
RESERVED = f"{root}/specs/cluster/reserved-prefixes.yaml"

ICONS = {
    "/favicon.ico": "/bff/public/favicon.ico",
    "/apple-touch-icon.png": "/bff/public/apple-touch-icon.png",
}

passed = failed = 0


def ok(msg):
    global passed
    passed += 1
    print(f"  PASS {msg}")


def bad(msg):
    global failed
    failed += 1
    print(f"  FAIL {msg}")


def ant_to_re(pattern):
    out, i = [], 0
    while i < len(pattern):
        if pattern.startswith("**", i):
            out.append(".*")
            i += 2
        elif pattern[i] == "*":
            out.append("[^/]*")
            i += 1
        else:
            out.append(re.escape(pattern[i]))
            i += 1
    return re.compile("^" + "".join(out) + "$")


def host_re(pattern):
    # Host predicate: `*` is one DNS label, `**` any number.
    out = []
    for part in pattern.split("."):
        out.append({"*": "[^.]+", "**": ".+"}.get(part, re.escape(part)))
    return re.compile("^" + r"\.".join(out) + "$")


def split_predicate(p):
    name, _, value = p.partition("=")
    return name.strip(), value


def route(rid, uri, preds, filters):
    return {"id": rid, "uri": uri, "preds": preds, "filters": [str(f) for f in (filters or [])]}


def load_compose(path):
    doc = yaml.safe_load(open(path))
    raw = doc["spring"]["cloud"]["gateway"]["server"]["webflux"]["routes"]
    return [route(r["id"], r["uri"], [split_predicate(p) for p in r.get("predicates", [])],
                  r.get("filters")) for r in raw]


def chart_routes(raw):
    out = []
    for r in raw:
        preds = []
        if r.get("host"):
            preds.append(("Host", r["host"]))
        if r.get("path"):
            preds.append(("Path", r["path"]))
        if r.get("header"):
            preds.append(("Header", r["header"]))
        out.append(route(r["id"], r["uri"], preds, r.get("filters")))
    return out


def load_cluster(path):
    for doc in yaml.safe_load_all(open(path)):
        if doc and doc.get("kind") == "Application":
            values = yaml.safe_load(doc["spec"]["source"]["helm"]["values"])
            return chart_routes(values["routes"])
    raise SystemExit(f"FATAL: no Application in {path}")


def load_template(path):
    text = open(path).read()
    text = text.replace("{{BRAND}}", "example").replace("{{CLUSTER_DOMAIN}}", "example.test")
    for doc in yaml.safe_load_all(text):
        if doc and doc.get("kind") == "Application":
            values_text = doc["spec"]["source"]["helm"]["values"]
            # Plain {{NAME}} values the routes do not use are filled with a stand-in.
            # A block helper ({{#if}}, {{/if}}, {{else}}) would make this simulation
            # guess which branch renders, so it refuses instead.
            blocks = sorted(set(re.findall(r"\{\{\s*[#/^>!][^}]*\}\}|\{\{\s*else\s*\}\}", values_text)))
            if blocks:
                raise SystemExit(f"FATAL: block helpers in {path} values: {blocks}")
            values_text = re.sub(r"\{\{[A-Z0-9_]+\}\}", "placeholder", values_text)
            return chart_routes(yaml.safe_load(values_text)["routes"])
    raise SystemExit(f"FATAL: no Application in {path}")


def matches(r, method, path, headers):
    for name, value in r["preds"]:
        if name == "Path":
            if not any(ant_to_re(p.strip()).match(path) for p in value.split(",") if p.strip()):
                return False
        elif name == "Host":
            host = headers.get("host", "").split(":")[0]
            if not any(host_re(p.strip()).match(host) for p in value.split(",") if p.strip()):
                return False
        elif name == "Header":
            hname, _, regex = value.partition(",")
            got = headers.get(hname.strip().lower())
            if got is None or not re.fullmatch(regex.strip(), got):
                return False
        elif name == "Method":
            if method not in [m.strip() for m in value.split(",")]:
                return False
        else:
            raise SystemExit(f"FATAL: route {r['id']}: predicate {name} not simulated")
    return True


def winner(routes, method, path, headers):
    for r in routes:
        if matches(r, method, path, headers):
            return r
    return None


tables = {
    "compose": (load_compose(COMPOSE_FE), "hugmesh-admin-bff-api", "hugmesh.net"),
    "cluster": (load_cluster(CLUSTER_FE), "hugmesh-admin-bff-api", "hugmesh.net"),
    "template": (load_template(TEMPLATE_FE), "example-admin-bff-api", "example.test"),
}

print("== the icon paths reach admin-bff's public icon with the browser's Host ==")
for name, (routes, admin_bff, domain) in tables.items():
    hosts = [domain, "brandb.example", f"alice.{domain}"]
    for path, target in ICONS.items():
        for host in hosts:
            for accept in ("image/avif,image/webp,*/*", "text/html,application/xhtml+xml"):
                where = f"{name}: GET {path} Host={host} Accept={accept.split(',')[0]}"
                r = winner(routes, "GET", path, {"host": host, "accept": accept})
                if r is None:
                    bad(f"{where}: no route matches")
                    continue
                if f"//{admin_bff}" not in r["uri"]:
                    bad(f"{where}: route {r['id']} goes to {r['uri']}, not admin-bff")
                    continue
                problems = []
                if "PreserveHostHeader" not in r["filters"]:
                    problems.append("no PreserveHostHeader")
                if f"SetPath={target}" not in r["filters"]:
                    problems.append(f"no SetPath={target}")
                if problems:
                    bad(f"{where}: route {r['id']}: {', '.join(problems)} (filters {r['filters']})")
                else:
                    ok(f"{where} -> {r['id']}")

print("== the saved domain theme reaches admin-bff with the browser's Host (hugmesh-host-shell#294) ==")
# The superadmin gateway serves the shell and the sign-in page too, under one host.
theme_tables = {
    **tables,
    "superadmin cluster": (load_cluster(CLUSTER_SA), "hugmesh-admin-bff-api", "superadmin.hugmesh.net"),
    "superadmin template": (load_template(TEMPLATE_SA), "example-admin-bff-api", "superadmin.example.test"),
}
for name, (routes, admin_bff, domain) in theme_tables.items():
    hosts = [domain] if name.startswith("superadmin") else [domain, "brandb.example", f"alice.{domain}"]
    for host in hosts:
        where = f"{name}: GET /bff/public/theme.css Host={host}"
        r = winner(routes, "GET", "/bff/public/theme.css", {"host": host, "accept": "text/css,*/*;q=0.1"})
        if r is None or f"//{admin_bff}" not in r["uri"]:
            bad(f"{where}: does not reach admin-bff ({r and r['id']})")
        elif "PreserveHostHeader" not in r["filters"]:
            bad(f"{where}: route {r['id']} drops the browser's Host, so every domain gets the mesh default")
        elif any(f.startswith(("SetPath", "StripPrefix", "RewritePath")) for f in r["filters"]):
            bad(f"{where}: route {r['id']} changes the path (filters {r['filters']})")
        else:
            ok(f"{where} -> {r['id']}")

print("== access: PUBLIC fe rows and reserved labels ==")
schema = open(SCHEMA).read()
for path in ICONS:
    row = re.search(r"\('hugmesh-fe-gateway',\s*'" + re.escape(path) + r"',\s*'PUBLIC',\s*true\)", schema)
    if row:
        ok(f"route-access seed: {path} is a PUBLIC fe row")
    else:
        bad(f"route-access seed: no PUBLIC fe row for {path}")
if re.search(r"\('hugmesh-superadmin-gateway',\s*'/bff/public/theme\.css',\s*'PUBLIC',\s*true\)", schema):
    ok("route-access seed: /bff/public/theme.css is a PUBLIC superadmin row")
else:
    bad("route-access seed: no PUBLIC superadmin row for /bff/public/theme.css")
reserved = yaml.safe_load(open(RESERVED))["spec"]["reserved"]
for label in (p.lstrip("/") for p in ICONS):
    if label in reserved:
        ok(f"reserved-prefixes: {label} is reserved")
    else:
        bad(f"reserved-prefixes: {label} is not reserved")

print(f"\n{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
