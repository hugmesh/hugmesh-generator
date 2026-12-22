#!/usr/bin/env bash
# =============================================================================
# test-tenancy-default-domain.sh — a domain-scoped service with no re-stamp
# migration must keep its own Casdoor issuer mapped to domain "default"
# (hugmesh-generator#344).
#
# WHAT GOES WRONG. Every domain-scoped first-party service (admin-bff, user-bff,
# forum-bff, mod-bff, owncast-bff, tube-bff, mesh-bff, character-forge-bff,
# federation-api) stamps its rows domain='default' (Liquibase `domain` columns with
# defaultValue="default") and scopes reads through commons' DomainRegistry. With
# APP_TENANCY_ISSUERS unset, the registry seeds {CASDOOR_ISSUER_URI -> "default"} and
# every principal resolves to "default", which matches every row. Set it to
# "https://id.<domain>=<brand>" and domainOf() returns "<brand>": every
# `WHERE domain = ?` read stops matching the existing rows. A single pair leaves
# isMultiIssuer() false, so nothing fails closed: no 401, no error, the rows just
# vanish, and a ban (mod-bff mod_action) or suspension (admin-bff
# access_suspension) row left at 'default' silently stops applying. Only wiki-bff
# has the re-stamp migration that makes that switch safe (its
# 007-restamp-default-domain.xml); the other nine have none.
#
# WHAT THIS PINS, offline, over specs/cluster (no cluster, no network):
#   (1) For every container of every workload under specs/cluster/manifests, and
#       every kustomize patch string inside specs/cluster/apps, that sets
#       CASDOOR_ISSUER_URI and APP_TENANCY_ISSUERS: the value is a literal (a
#       valueFrom cannot be read offline), and the container's own
#       CASDOOR_ISSUER_URI appears in it mapped to exactly "default". Other
#       issuers may map to any brand: ADDING a brand beside the central issuer is
#       the safe shape the local stack and the games two-realm pairing already use.
#       Workloads in RESTAMP_READY (wiki-bff-api) are exempt, because their
#       migration moves the rows in the same boot.
#   (2) Each of the nine services' deployment.yaml carries the warning comment
#       that names hugmesh-generator#344, so the reason cannot be dropped from the
#       one place someone would edit.
#   (3) Self-test: the checker is run against synthetic manifests first. A
#       central issuer mapped to a brand, a central issuer missing from the list,
#       and a valueFrom each FAIL; "<central>=default,<other>=brand" and an exempt
#       wiki-bff mapping each PASS. A checker that passes everything fails here.
#
#   bash tests/scripts/test-tenancy-default-domain.sh
#   TENANCY_ROOT=<other checkout> bash tests/scripts/test-tenancy-default-domain.sh
#
# Needs bash + python3 + PyYAML.
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${TENANCY_ROOT:-$(cd "${HERE}/../.." && pwd)}"

command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 not available"; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "  FAIL PyYAML is required (pip install pyyaml / apk add py3-yaml)"; exit 2; }

python3 - "${REPO}" <<'PY'
import glob
import os
import sys
import tempfile

import yaml

REPO = sys.argv[1]
RESTAMP_READY = {"wiki-bff-api"}
WARNED = ["forum-bff-api", "admin-bff-api", "user-bff-api", "mod-bff-api", "owncast",
          "tube", "federation-api", "mesh-bff-api", "character-forge-bff-api"]
WORKLOADS = {"Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob"}

passed = 0
failed = 0


def ok(msg):
    global passed
    passed += 1
    print(f"  ok   {msg}")


def bad(msg):
    global failed
    failed += 1
    print(f"  FAIL {msg}")


def pod_spec(doc):
    spec = (doc or {}).get("spec") or {}
    if doc.get("kind") == "CronJob":
        spec = ((spec.get("jobTemplate") or {}).get("spec") or {})
    return ((spec.get("template") or {}).get("spec") or {})


def containers(doc):
    ps = pod_spec(doc)
    return (ps.get("initContainers") or []) + (ps.get("containers") or [])


def env_of(c):
    out = {}
    for e in c.get("env") or []:
        if isinstance(e, dict) and "name" in e:
            out[e["name"]] = e
    return out


def check_doc(doc, where):
    """[(ok?, message)] for every container in one workload doc that sets both."""
    results = []
    if not isinstance(doc, dict) or doc.get("kind") not in WORKLOADS:
        return results
    name = (doc.get("metadata") or {}).get("name") or "?"
    for c in containers(doc):
        env = env_of(c)
        if "APP_TENANCY_ISSUERS" not in env or "CASDOOR_ISSUER_URI" not in env:
            continue
        label = f"{where}: {doc.get('kind')}/{name} container {c.get('name')}"
        if name.removeprefix("hugmesh-") in RESTAMP_READY:
            results.append((True, f"{label}: exempt (its re-stamp migration moves the rows)"))
            continue
        ten, iss = env["APP_TENANCY_ISSUERS"], env["CASDOOR_ISSUER_URI"]
        if "value" not in ten or "value" not in iss:
            results.append((False, f"{label}: APP_TENANCY_ISSUERS or CASDOOR_ISSUER_URI is "
                                   "not a literal value, so the mapping cannot be checked"))
            continue
        central = str(iss["value"]).strip()
        pairs = {}
        for part in str(ten["value"]).split(","):
            part = part.strip()
            if not part:
                continue
            k, _, v = part.rpartition("=")
            pairs[k.strip()] = v.strip()
        if central not in pairs:
            results.append((False, f"{label}: APP_TENANCY_ISSUERS does not map its own issuer "
                                   f"{central}; it must stay {central}=default (#344)"))
        elif pairs[central] != "default":
            results.append((False, f"{label}: maps its own issuer {central} to "
                                   f"{pairs[central]!r}, which strands every domain='default' "
                                   "row; this service has no re-stamp migration (#344)"))
        else:
            results.append((True, f"{label}: {central}=default"))
    return results


def docs_in_file(path):
    with open(path, encoding="utf-8") as fh:
        return [d for d in yaml.safe_load_all(fh) if isinstance(d, dict)]


def patch_docs(app):
    """Workload docs inside an Application's kustomize patch strings."""
    out = []
    spec = (app or {}).get("spec") or {}
    sources = [spec.get("source") or {}] + list(spec.get("sources") or [])
    tmpl = ((spec.get("template") or {}).get("spec") or {})
    sources += [tmpl.get("source") or {}] + list(tmpl.get("sources") or [])
    for src in sources:
        for p in ((src.get("kustomize") or {}).get("patches") or []):
            text = p.get("patch") if isinstance(p, dict) else None
            if not text:
                continue
            try:
                out += [d for d in yaml.safe_load_all(text) if isinstance(d, dict)]
            except yaml.YAMLError:
                pass
    return out


def scan(root):
    results = []
    mroot = os.path.join(root, "specs", "cluster", "manifests")
    for path in sorted(glob.glob(os.path.join(mroot, "**", "*.yaml"), recursive=True)):
        try:
            docs = docs_in_file(path)
        except yaml.YAMLError:
            continue
        rel = os.path.relpath(path, root)
        for d in docs:
            results += check_doc(d, rel)
    for path in sorted(glob.glob(os.path.join(root, "specs", "cluster", "apps", "*.yaml"))):
        try:
            docs = docs_in_file(path)
        except yaml.YAMLError:
            continue
        rel = os.path.relpath(path, root)
        for app in docs:
            for d in patch_docs(app):
                results += check_doc(d, rel + " (kustomize patch)")
    return results


def fixture(name, env):
    return {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": name},
            "spec": {"template": {"spec": {"containers": [{"name": name, "env": env}]}}}}


C = "https://id.hugmesh.net"

print("== 3. the checker against synthetic manifests ==")
cases = [
    ("central mapped to a brand", False, fixture("hugmesh-admin-bff-api", [
        {"name": "CASDOOR_ISSUER_URI", "value": C},
        {"name": "APP_TENANCY_ISSUERS", "value": f"{C}=hugmesh"}])),
    ("central missing from the list", False, fixture("mod-bff-api", [
        {"name": "CASDOOR_ISSUER_URI", "value": C},
        {"name": "APP_TENANCY_ISSUERS", "value": "https://id.acme.example=acme"}])),
    ("APP_TENANCY_ISSUERS from a Secret", False, fixture("user-bff-api", [
        {"name": "CASDOOR_ISSUER_URI", "value": C},
        {"name": "APP_TENANCY_ISSUERS", "valueFrom": {"secretKeyRef": {"name": "x", "key": "y"}}}])),
    ("central kept at default, a brand added", True, fixture("forum-bff-api", [
        {"name": "CASDOOR_ISSUER_URI", "value": C},
        {"name": "APP_TENANCY_ISSUERS", "value": f"{C}=default,https://id.acme.example=acme"}])),
    ("wiki-bff is exempt", True, fixture("hugmesh-wiki-bff-api", [
        {"name": "CASDOOR_ISSUER_URI", "value": C},
        {"name": "APP_TENANCY_ISSUERS", "value": f"{C}=hugmesh"}])),
]
for title, want, doc in cases:
    got = check_doc(doc, "fixture")
    verdict = bool(got) and all(r[0] for r in got)
    if verdict == want:
        ok(f"{title}: {'PASS' if want else 'FAIL'} as it should")
    else:
        bad(f"{title}: the checker said {'PASS' if verdict else 'FAIL'}: {got}")

# the same through the patch-string path an Application carries
app = {"kind": "Application", "spec": {"source": {"kustomize": {"patches": [
    {"patch": yaml.safe_dump(cases[0][2])}]}}}}
if any(not r[0] for d in patch_docs(app) for r in check_doc(d, "fixture app")):
    ok("a bad mapping inside an Application's kustomize patch is caught")
else:
    bad("a bad mapping inside an Application's kustomize patch was not caught")

print("== 1. the tree ==")
results = scan(REPO)
for good, msg in results:
    (ok if good else bad)(msg)
if not results:
    ok("no domain-scoped workload sets APP_TENANCY_ISSUERS beside CASDOOR_ISSUER_URI "
       "(the registry falls back to <issuer>=default)")

print("== 2. the warning stays where someone would edit ==")
for d in WARNED:
    p = os.path.join(REPO, "specs", "cluster", "manifests", d, "deployment.yaml")
    try:
        text = open(p, encoding="utf-8").read()
    except OSError as e:
        bad(f"{d}: {e}")
        continue
    if "hugmesh-generator#344" in text and "APP_TENANCY_ISSUERS" in text:
        ok(f"{d}/deployment.yaml carries the #344 warning")
    else:
        bad(f"{d}/deployment.yaml lost the #344 APP_TENANCY_ISSUERS warning")

print(f"RESULT: {passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
PY
