#!/usr/bin/env python3
"""Static referential-integrity checks over a specs/cluster tree.

Usage: cluster_manifest_integrity.py <path-to-specs/cluster>
Exit 0 = every check passed. Exit 1 = at least one check failed.

Driven by tests/scripts/test-cluster-manifest-integrity.sh, which also runs the
negative controls (each check is re-run against a deliberately corrupted copy of
the tree and must bite). See that script's header for the shipped defects this
gate exists to catch.

Deliberately dependency-light: PyYAML + bash only, so it runs in the
`python:3-slim` CI image with no cluster, no kubectl and no network.
"""
import base64
import binascii
import glob
import copy
import json
import os
import posixpath
import re
import shutil
import subprocess
import sys
import tempfile
from collections import defaultdict

import yaml

# ── allowlists ───────────────────────────────────────────────────────────────
# Namespaces the platform does NOT declare with a `kind: Namespace` manifest but
# which legitimately exist: upstream operator/add-on namespaces that their own
# ArgoCD Application creates via `CreateNamespace=true`, plus kube-system.
# A namespace that is neither declared here nor created in-repo is drift (e.g.
# the pre-rebrand backend namespace, which nothing anywhere creates).
EXTERNAL_NAMESPACES = {
    "argocd",            # ArgoCD's own install namespace (apps/00-argocd bootstrap)
    "external-secrets",  # ESO operator (apps/03-external-secrets, CreateNamespace=true)
    "hugmesh-casdoor",   # Casdoor chart release ns (apps/05-casdoor, CreateNamespace=true)
    "ingress-nginx",     # public ingress controller chart
    "ingress-nginx-internal",  # in-cluster/PKI ingress controller chart
    "keda",              # KEDA autoscaler chart
    "kube-system",       # kubelet/metrics-server/CNI add-ons
    "kyverno",           # Kyverno policy engine chart
    "tigera-operator",   # Calico operator chart
    "velero",            # Velero backup chart
}

# Publicly-routed gateway targets whose Service object is NOT authored under
# manifests/: they are rendered by a Helm chart or an ApplicationSet template.
# Keyed "<service>.<namespace>" — narrow and explicit on purpose.
ROUTE_SERVICE_ALLOW = {
    # the four gateways themselves — charts/hugmesh-gateway renders their Service
    # from `.Values.instance.name` (apps/20-gateway-*.yaml, 22-gateway-superadmin).
    "hugmesh-pki-gateway.hugmesh-pki",
    "hugmesh-be-gateway.hugmesh-backend",
    "hugmesh-fe-gateway.hugmesh-frontend",
    "hugmesh-superadmin-gateway.hugmesh-pki",
    # per-instance game-server console, rendered by the 13c ApplicationSet.
    "games-instances-console.hugmesh-games-instances",
    # ── REMOVED 2026-08-26: "hugmesh-superadmin-service-catalog-ui.hugmesh-frontend",
    # exempted here with the rationale "rendered by the service-catalog-builder
    # ApplicationSet (apps/54-service-catalog-builder.yaml)". EVERY CLAUSE OF THAT
    # SENTENCE WAS FALSE. apps/54 is `kind: Application`, not an ApplicationSet — it
    # has no generator and no template, so it renders nothing per-anything. Its
    # `source.path` is manifests/service-catalog-builder, whose kustomization lists
    # exactly one resource (namespace-and-netpol.yaml): a Namespace and a
    # default-deny NetworkPolicy. No Service, no Deployment, nothing that could
    # produce one. The Service simply did not exist, the superadmin gateway's
    # service-catalog route resolved to nothing, and this entry is what kept the gate
    # green about it for weeks.
    #
    # A false exemption is worse than a missing check: the check RAN, PASSED, and
    # printed a number that counted this route as resolved. The Deployment + Service
    # now exist (manifests/superadmin-service-catalog-ui/), so nothing needs
    # exempting — [route-service] resolves it for real.
    #
    # RULE FOR THIS SET, learned here: an entry's rationale must name a file whose
    # CONTENT renders the Service. Before adding one, open that file and confirm it
    # has a template that emits `kind: Service`. "An ApplicationSet somewhere makes
    # it" is not evidence; it is what this entry said.
}

# `pki_int/issue/<role>` references whose issuing role is KNOWINGLY not created
# by vault-pki-init yet. Each must be documented as dark at its reference site.
PKI_ROLES_KNOWN_UNPROVISIONED = {
    # manifests/external-secrets/meshbridge-externalsecrets.yaml says so inline:
    # "Requires a `meshbridge-client` issuing role in the Vault PKI loop
    #  ... until then the Secret never materializes and the pod mounts it optional:".
    "meshbridge-client",
    # manifests/cassandra-hardening ships DARK behind a manual-sync Application
    # (apps/00a-cassandra-hardening.yaml: hugmesh.net/ships: dark).
    "cassandra",
    # manifests/appstore-service-cert is a TEMPLATE: the admin-BFF patches its issue path
    # to the service's own runtime role (pki_int/issue/appstore-<domain>-<service>) at
    # provision time, so the unpatched placeholder names a role that must never exist.
    # [appstore-cert-template] pins that.
    "appstore-template-unpatched",
}

# Postgres workloads NOT covered by ADR-32's per-pod db-ingress isolation.
# These are pre-existing KNOWN GAPS, not approvals — recorded here so the check
# catches NEW drift (which is how mesh-bff-db slipped in) instead of being
# deleted for being red. Keyed "<app-label>.<namespace>".
DB_ISOLATION_KNOWN_GAPS = {
    # test-runner-only Akkoma federation peer; manifests/test-runner is deleted
    # from every prod tree (see the lint:prod-hygiene bake), so it never ships.
    "akkoma-peer-db.hugmesh-backend",
    # casdoor-pg / casdoor-games-pg USED TO SIT HERE. ADR-32 had scoped itself to
    # the backend BFF/federation Postgres pods + route-access-db + Cassandra, so
    # the identity provider's own stores stayed reachable from every pod in their
    # namespace plus tier-ingress' cross-namespace from-set — carried as a TODO on
    # this list rather than fixed. Both now get the standard treatment (a per-pod
    # policy in networkpolicy/db-ingress.yaml + the paired `app NotIn` exclusion in
    # tier-ingress.yaml), so the check enforces them like every other database and
    # nothing needs exempting. Do not re-add an entry here to make a red go green:
    # this set exists so NEW drift is caught, and every entry left in it is a hole
    # that is still open.
}

# Distinct workload names that intentionally SHARE one MCS category, with the
# reason. docs/SECURITY.md's rule is "no two workloads may share one". Each entry
# names workloads that must reach the same category-labelled volume, with its note in
# SECURITY.md (the Cassandra Jobs; the tube download worker).
MCS_SHARED_OK = {
    # cassandra-bootstrap was `cassandra-bootstrap-roles` while it lived in the
    # dark cassandra-hardening overlay; it is now the LIVE keyspace+role bootstrap
    # (manifests/cassandra-init). Same workload, same reason for the shared
    # category — only the name changed.
    "s0:c63": {"cassandra-bootstrap", "cassandra-tls-keystore-builder"},
    # The LocalTube download worker writes the media files the tube pod's tube-media
    # sidecar serves, on the same node-pinned tube-content volume (a local-path PV the
    # kubelet does not relabel), so both must run at the tube category.
    # docs/SECURITY.md "`tube` download-worker MCS note" (hugmesh-tube-bff-api#7).
    "s0:c55": {"hugmesh-tube", "tube-downloader"},
    # Each brand's kiwix-serve reads the ZIM files the wiki-snapshot CronJob writes, on
    # the same wiki-snapshots volume (a local-path PV the kubelet does not relabel), so
    # it runs at the snapshot job's category. docs/SECURITY.md "`wiki-kiwix` MCS note"
    # (hugmesh-wiki-bff-api#40).
    "s0:c98": {"wiki-snapshot", "wiki-kiwix"},
}

WORKLOAD_KINDS = ("Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob")

failures = []
notes = []


def fail(check, msg):
    failures.append((check, msg))


def ok(check, msg):
    notes.append((check, msg))


# ── loaders ──────────────────────────────────────────────────────────────────
class DupKeyLoader(yaml.SafeLoader):
    """SafeLoader that REJECTS duplicate mapping keys.

    Plain safe_load silently applies last-wins, which is exactly how two fused
    Kubernetes objects (duplicate apiVersion/kind/metadata/spec) slipped through
    review AND through `kustomize build` reporting only a vague complaint.
    """


def _no_dup(loader, node, deep=False):
    mapping = {}
    for key_node, value_node in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in mapping:
            raise yaml.constructor.ConstructorError(
                None, None,
                "duplicate key %r (line %d)" % (key, key_node.start_mark.line + 1),
                node.start_mark)
        mapping[key] = loader.construct_object(value_node, deep=deep)
    return mapping


DupKeyLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _no_dup)


_DUMP_CACHE = {}


def dump_of(doc):
    key = id(doc)
    if key not in _DUMP_CACHE:
        _DUMP_CACHE[key] = yaml.safe_dump(doc)
    return _DUMP_CACHE[key]


def yaml_files(root):
    for dirpath, _dirnames, filenames in os.walk(root):
        # Helm chart templates are Go templates, not YAML — excluded by design.
        if os.sep + "charts" + os.sep in dirpath + os.sep and "templates" in dirpath.split(os.sep):
            continue
        for name in sorted(filenames):
            if name.endswith((".yaml", ".yml")):
                yield os.path.join(dirpath, name)


_DOC_CACHE = {}
_TEXT_CACHE = {}


def docs_of(path):
    """Parsed documents of one file. Cached: nine checks walk the same ~430 files
    and a re-parse each time makes the gate too slow to sit in the lint stage."""
    if path not in _DOC_CACHE:
        try:
            _DOC_CACHE[path] = [d for d in yaml.safe_load_all(open(path, encoding="utf-8"))
                                if isinstance(d, dict)]
        except Exception:
            _DOC_CACHE[path] = []
    return _DOC_CACHE[path]


def text_of(path):
    if path not in _TEXT_CACHE:
        _TEXT_CACHE[path] = open(path, encoding="utf-8", errors="replace").read()
    return _TEXT_CACHE[path]


# ── 1/2) YAML validity + duplicate keys ──────────────────────────────────────
def check_yaml(root):
    scanned = parse_bad = dup_bad = 0
    for path in yaml_files(root):
        scanned += 1
        rel = os.path.relpath(path, root)
        try:
            docs = list(yaml.safe_load_all(open(path, encoding="utf-8")))
        except Exception as exc:
            parse_bad += 1
            _DOC_CACHE.setdefault(path, [])
            fail("[yaml-parse]", "%s does not parse: %s" % (rel, str(exc).replace("\n", " ")[:200]))
            continue
        # The same parse docs_of() would do (safe_load_all, dicts kept): seed its
        # cache so the later checks do not parse every file a third time. YAML
        # parsing is most of a checker run, and the suite runs the checker ~200 times.
        _DOC_CACHE.setdefault(path, [d for d in docs if isinstance(d, dict)])
        try:
            list(yaml.load_all(open(path, encoding="utf-8"), DupKeyLoader))
        except yaml.constructor.ConstructorError as exc:
            dup_bad += 1
            fail("[yaml-duplicate-key]",
                 "%s has a duplicate mapping key (two objects fused into one document?): %s"
                 % (rel, exc.problem))
        except Exception as exc:
            dup_bad += 1
            fail("[yaml-duplicate-key]", "%s: %s" % (rel, str(exc).replace("\n", " ")[:200]))
    if not parse_bad:
        ok("[yaml-parse]", "all %d YAML files under specs/cluster parse" % scanned)
    if not dup_bad:
        ok("[yaml-duplicate-key]", "no duplicate mapping keys in %d YAML files" % scanned)


# ── 3) namespace referential integrity ───────────────────────────────────────
NS_URI_RE = re.compile(r"[a-z0-9][a-z0-9.-]*\.([a-z0-9][a-z0-9-]*)\.svc\.cluster\.local")


def check_namespaces(root):
    created = set()
    for path in yaml_files(root):
        for d in docs_of(path):
            if d.get("kind") == "Namespace":
                created.add(d.get("metadata", {}).get("name"))
    known = created | EXTERNAL_NAMESPACES
    used = defaultdict(set)
    for path in yaml_files(root):
        rel = os.path.relpath(path, root)
        for d in docs_of(path):
            ns = (d.get("metadata") or {}).get("namespace")
            if ns:
                used[ns].add(rel)
            if d.get("kind") == "Application":
                dns = ((d.get("spec") or {}).get("destination") or {}).get("namespace")
                if dns:
                    used[dns].add(rel)
            if d.get("kind") == "Kustomization" and d.get("namespace"):
                used[d["namespace"]].add(rel)
        text = text_of(path)
        for m in NS_URI_RE.finditer(text):
            used[m.group(1)].add(rel)
    bad = 0
    for ns in sorted(used):
        if "$" in ns or "{" in ns:      # ${BUILD_NAMESPACE} style placeholders
            continue
        if ns in known:
            continue
        bad += 1
        fail("[namespace]",
             "namespace %r is referenced but NOTHING creates it (no kind: Namespace, "
             "not an upstream add-on ns); referenced from: %s"
             % (ns, ", ".join(sorted(used[ns])[:4])))
    if not bad:
        ok("[namespace]", "every referenced namespace is created in-repo or a known add-on ns "
                          "(%d in-repo, %d external)" % (len(created), len(EXTERNAL_NAMESPACES)))


# ── 4) gateway route uri -> Service resolution ───────────────────────────────
URI_RE = re.compile(r"^https?://([a-z0-9][a-z0-9.-]*?)\.([a-z0-9][a-z0-9-]*)\.svc\.cluster\.local(?::\d+)?/?$")


def _services(root):
    svc = set()
    for dirpath, _dn, filenames in os.walk(root):
        defns = None
        kz = os.path.join(dirpath, "kustomization.yaml")
        if os.path.exists(kz):
            try:
                defns = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("namespace")
            except Exception:
                defns = None
        for name in filenames:
            if not name.endswith((".yaml", ".yml")):
                continue
            for d in docs_of(os.path.join(dirpath, name)):
                if d.get("kind") == "Service":
                    m = d.get("metadata") or {}
                    svc.add("%s.%s" % (m.get("name"), m.get("namespace") or defns))
    return svc


def _gateways(root):
    """-> {gateway-instance-name: [route dicts]} from the four gateway Applications."""
    out = {}
    appdir = os.path.join(root, "apps")
    if not os.path.isdir(appdir):
        return out
    for name in sorted(os.listdir(appdir)):
        if "gateway" not in name or not name.endswith(".yaml"):
            continue
        for d in docs_of(os.path.join(appdir, name)):
            if d.get("kind") != "Application":
                continue
            values = (((d.get("spec") or {}).get("source") or {}).get("helm") or {}).get("values")
            if not isinstance(values, str):
                continue
            try:
                v = yaml.safe_load(values)
            except Exception:
                continue
            inst = ((v or {}).get("instance") or {}).get("name")
            if inst:
                out[inst] = (v or {}).get("routes") or []
    return out


def check_route_services(root):
    svc = _services(root)
    bad = 0
    total = 0
    for gw, routes in sorted(_gateways(root).items()):
        for r in routes:
            uri = (r or {}).get("uri") or ""
            m = URI_RE.match(uri)
            if not m:
                continue          # non-cluster (lb://, external https://…) — out of scope
            total += 1
            key = "%s.%s" % (m.group(1), m.group(2))
            if key in svc or key in ROUTE_SERVICE_ALLOW:
                continue
            bad += 1
            fail("[route-service]",
                 "gateway %s route %r targets %s but no Service %r exists in namespace %r"
                 % (gw, r.get("id"), uri, m.group(1), m.group(2)))
    if not bad:
        ok("[route-service]", "all %d in-cluster gateway route targets resolve to a real Service" % total)


# ── 4b) a gateway-to-gateway relay MUST preserve the original Host ───────────
# hugmesh-generator#622. The be gateway's `headscale-forward` route relays
# Host=scale.<domain> to the pki gateway, whose own `headscale` route (and the
# SecurityConfig host gate in front of it) match on that same Host. Spring Cloud
# Gateway sends the UPSTREAM URI's host unless the route carries the
# PreserveHostHeader filter, so without it the pki gateway sees
# hugmesh-pki-gateway.hugmesh-pki.svc.cluster.local, no route matches, and headscale
# is unreachable through the only external path. Nothing else sets the filter, so
# nothing else would notice. The rule is stated generally: any HOST-predicated route
# whose target is itself a gateway Service must preserve the Host. The brand twin
# (templates/apps/20-gateway-be.yaml.hbs) is checked as text, because
# `{{BRAND}}` is not valid YAML.
GATEWAY_URI_RE = re.compile(r"^https?://[a-z0-9{}.-]*-gateway\.[a-z0-9{}.-]+")
def _brand_relay_preserves_host(text):
    """Line scan of the .hbs twin (not YAML): the `headscale-forward` route block, ended
    by the next `- id:` at the same indent, must list `- PreserveHostHeader`. Line-based
    on purpose: a nested-quantifier regex over this text backtracks catastrophically on
    the very miss it exists to report."""
    lines = text.split("\n")
    for n, ln in enumerate(lines):
        m = re.match(r"^(\s*)- id: headscale-forward\s*$", ln)
        if not m:
            continue
        indent = len(m.group(1))
        for nxt in lines[n + 1:]:
            if nxt.lstrip().startswith("- id: ") and len(nxt) - len(nxt.lstrip()) <= indent:
                break
            if nxt.strip() == "- PreserveHostHeader":
                return True
        return False
    return False


def check_gateway_relay_host(root):
    relays = 0
    bad = 0
    for gw, routes in sorted(_gateways(root).items()):
        for r in routes:
            r = r or {}
            if not r.get("host") or not GATEWAY_URI_RE.match(r.get("uri") or ""):
                continue
            relays += 1
            if "PreserveHostHeader" not in [str(f).split("=")[0] for f in (r.get("filters") or [])]:
                bad += 1
                fail("[relay-host]",
                     "gateway %s route %r relays Host=%s to another gateway (%s) without the "
                     "PreserveHostHeader filter, so the upstream gateway sees its own Service DNS "
                     "name and its host-predicated routes can never match"
                     % (gw, r.get("id"), r.get("host"), r.get("uri")))
    if not relays:
        fail("[relay-host]", "found no host-predicated gateway-to-gateway route at all; the "
             "be gateway headscale-forward relay is gone or this check went vacuous")
        return
    tpl_dir = os.environ.get("HUGMESH_TEMPLATES_DIR") or os.path.join(root, "..", "..", "templates")
    tpl = os.path.join(tpl_dir, "apps", "20-gateway-be.yaml.hbs")
    if os.path.isfile(tpl):
        if not _brand_relay_preserves_host(text_of(tpl)):
            bad += 1
            fail("[relay-host]", "templates/apps/20-gateway-be.yaml.hbs headscale-forward route has "
                 "no PreserveHostHeader filter (the brand twin drifted from specs/cluster)")
    if not bad:
        ok("[relay-host]", "all %d host-predicated gateway-to-gateway relays preserve the Host header" % relays)


# ── 5) route-access seed rows -> real gateway ids ────────────────────────────
def sql_without_comments(text):
    """The SQL with its `--` line comments removed, single-quoted literals respected.

    A COMMENTED-OUT SEED ROW IS NOT A SEED ROW. Matching a `('<gw>', '<pattern>',`
    row against the raw file text lets

        -- DISABLED ('hugmesh-superadmin-gateway', '/superadmin/service-catalog/**', ...

    satisfy a check whose entire purpose is that the row is SEEDED: initdb never
    executes it, decide() returns NO_RULE, and the gateway forwards on the coarse
    authenticated() floor. That comment-token inversion is a standing trap in this
    repo — the fix is to strip comments BEFORE matching, not to trust an anchor
    alone (ROW_RE below anchors as well; belt and braces, since both are cheap).

    The single-quote state machine is not decoration: a route pattern or a
    rationale string may legitimately contain `--`, and cutting at the first one
    would silently truncate a real row and turn this into a false PASS in the other
    direction. `''` inside a literal is SQL's escaped quote and does not end it.
    """
    out = []
    for line in text.splitlines():
        in_str = False
        cut = None
        i = 0
        while i < len(line):
            ch = line[i]
            if in_str:
                if ch == "'":
                    if i + 1 < len(line) and line[i + 1] == "'":
                        i += 1          # '' — an escaped quote, still inside
                    else:
                        in_str = False
            elif ch == "'":
                in_str = True
            elif ch == "-" and i + 1 < len(line) and line[i + 1] == "-":
                cut = i
                break
            i += 1
        out.append(line if cut is None else line[:cut])
    return "\n".join(out)


ROW_RE = re.compile(r"^\s*\('([a-z0-9][a-z0-9-]*)'\s*,", re.M)


def check_route_access(root):
    schema = os.path.join(root, "manifests", "route-access", "initdb", "20-schema.sql")
    if not os.path.exists(schema):
        fail("[route-access-gateway]", "missing %s" % schema)
        return
    gateways = set(_gateways(root))
    if not gateways:
        fail("[route-access-gateway]", "could not read any gateway instance name from apps/*gateway*.yaml")
        return
    seen = defaultdict(int)
    for m in ROW_RE.finditer(open(schema, encoding="utf-8").read()):
        seen[m.group(1)] += 1
    bad = 0
    for gw in sorted(seen):
        if gw in gateways:
            continue
        bad += 1
        fail("[route-access-gateway]",
             "20-schema.sql seeds %d gateway_route_access row(s) for gateway id %r, which is not "
             "one of the deployed gateways (%s). Each gateway loads ONLY its own rows and "
             "default-denies a route with zero allow rows, so those rows are dead authz."
             % (seen[gw], gw, ", ".join(sorted(gateways))))
    if not bad:
        ok("[route-access-gateway]",
           "all %d seeded gateway ids match a deployed gateway" % len(seen))


# ── 5b) No gateway_route_access row ships a bare '/**' the admin API refuses ─
# Decision 61 (hugmesh-generator#347, operator answer 2026-09-18: "refuse —
# keep refusing it, change the seed"). hugmesh-admin-bff-api's AdminController.
# addRouteRule refuses a url_pattern whose first path segment is a bare
# wildcard ('/**' has none — ReservedNames.firstSegment returns "", and the
# ONLY explicit exception is the literal pattern '/'). So this platform must
# not SHIP a gateway_route_access row its own admin API can never recreate.
#
# ZERO exceptions (decision 79 = B, hugmesh-admin-bff-api#57, 2026-09-23).
# The one row decision 61 had to leave — the pki-gateway headscale catch-all
# (bug #15) — is gone: hugmesh-gateway#40 (f0faca1) moved that floor into the
# gateway's SecurityConfig, which requires ROLE_SUPERADMIN for every request on
# the `headscale` route's Host (apps/20-gateway-pki.yaml, Host=scale.<domain>,
# no Path predicate) ahead of PUBLIC_PATHS and ahead of the route-access
# filter, and dropped the row from CanonicalSeed.pki() and
# compose/route-access-seed.sql. This seed dropped it in the same decision.
#
# The exceptions set stays as the mechanism (an exception has to be argued
# here, in a reviewed diff), but it is EMPTY: any bare '/**' row is a finding,
# and a non-empty set whose row is absent is a finding too.
BARE_DOUBLE_STAR_EXCEPTIONS = frozenset()


def check_route_access_no_bare_wildcard(root):
    schema = os.path.join(root, "manifests", "route-access", "initdb", "20-schema.sql")
    if not os.path.exists(schema):
        fail("[route-access-wildcard]", "missing %s" % schema)
        return
    text = open(schema, encoding="utf-8").read()
    bad = []
    seen_exceptions = set()
    parsed = 0
    for m in ROW_FULL_RE.finditer(text):
        parsed += 1
        gateway, pattern, role, allow = m.group(1), m.group(2), m.group(3), m.group(4)
        if pattern != "/**":
            continue
        key = (gateway, role)
        if key in BARE_DOUBLE_STAR_EXCEPTIONS:
            seen_exceptions.add(key)
            continue
        bad.append("(%s, '/**', %s, %s)" % (gateway, role, allow))
    if parsed == 0:
        # With zero exceptions, "no bare row found" is the green answer, so a row
        # reader that stopped matching the INSERT shape would pass vacuously.
        fail("[route-access-wildcard]",
             "20-schema.sql parsed to ZERO gateway_route_access rows — the row shape "
             "changed under ROW_FULL_RE, so 'no bare /** row' would be vacuous")
        return
    if bad:
        fail("[route-access-wildcard]",
             "20-schema.sql ships a bare '/**' gateway_route_access row the admin-bff "
             "route-access CRUD can never recreate (AdminController.addRouteRule refuses "
             "any url_pattern whose first path segment is a bare wildcard): %s. Decision 61 "
             "= refuse (hugmesh-generator#347) and decision 79 = B "
             "(hugmesh-admin-bff-api#57) leave ZERO exceptions: replace it with explicit "
             "prefix rows, or move a Host-wide floor into the gateway SecurityConfig the "
             "way the pki headscale catch-all was (hugmesh-gateway#40)."
             % "; ".join(bad))
        return
    missing = BARE_DOUBLE_STAR_EXCEPTIONS - seen_exceptions
    if missing:
        fail("[route-access-wildcard]",
             "the documented bare-'/**' exception(s) %s are no longer in 20-schema.sql — "
             "either the row was silently dropped or BARE_DOUBLE_STAR_EXCEPTIONS is "
             "stale; update whichever changed." % sorted(missing))
        return
    ok("[route-access-wildcard]",
       "20-schema.sql ships no bare '/**' gateway_route_access row among its %d "
       "parsed rows (%d documented exception(s); decision 79 = B leaves none)"
       % (parsed, len(BARE_DOUBLE_STAR_EXCEPTIONS)))


# ── 6) Vault PKI issuing roles ───────────────────────────────────────────────
VAULT_STUB = r"""
set -u
vault() {
  case "${1:-}" in
    status) return 0 ;;
    "secrets") echo '{"pki_int/":{}}' ; return 0 ;;
    read)
      case "$*" in
        *-field=certificate*) echo "STUBCERT" ;;
      esac
      return 0 ;;
    write)
      case "${2:-}" in
        */roles/*) printf '%s\n' "${2##*/roles/}" >> "$ROLE_OUT" ;;
      esac
      return 0 ;;
  esac
  return 0
}
sleep() { return 0; }
export -f vault 2>/dev/null || true
. "$SCRIPT_PATH"
"""


def check_pki_roles(root):
    cm = os.path.join(root, "manifests", "vault-pki", "pki-init-configmap.yaml")
    if not os.path.exists(cm):
        fail("[pki-roles]", "missing %s" % cm)
        return
    try:
        script = yaml.safe_load(open(cm, encoding="utf-8"))["data"]["init-pki.sh"]
    except Exception as exc:
        fail("[pki-roles]", "could not extract init-pki.sh from the ConfigMap: %s" % exc)
        return

    # Run the REAL script under a vault stub so BASH — not a regex — decides what
    # the role word-list expands to. This is what catches the fused for-loop:
    # `bash -n` is happy with it because `for`/`app`/`in` are ordinary words
    # inside a for-list, and only expansion reveals the junk roles.
    with tempfile.TemporaryDirectory() as td:
        sp = os.path.join(td, "init-pki.sh")
        ro = os.path.join(td, "roles.txt")
        open(sp, "w", encoding="utf-8").write(script)
        open(ro, "w").close()
        env = dict(os.environ, SCRIPT_PATH=sp, ROLE_OUT=ro)
        proc = subprocess.run(["bash", "-c", VAULT_STUB], env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=60)
        created = [line.strip() for line in open(ro, encoding="utf-8") if line.strip()]
    if not created:
        fail("[pki-roles]", "executing init-pki.sh under a vault stub created ZERO issuing roles "
                            "(stderr: %s)" % proc.stderr.strip()[:300])
        return

    bad = 0
    # (a) no shell keyword / non-identifier ever becomes an issuing role. A role
    #     named `for` mints cluster-CA-chained server+client certs for CN `for`.
    # `app` and `entry` are the loop VARIABLE names this file has used over time;
    # a fused header puts the variable name itself into the word list, so both
    # stay listed even after a rename.
    shellish = {"for", "in", "do", "done", "app", "entry", "then", "fi", "else",
                "while", "case", "esac"}
    for role in created:
        if role in shellish or not re.fullmatch(r"[a-z0-9][a-z0-9.-]*", role):
            bad += 1
            fail("[pki-roles]",
                 "vault-pki-init would create issuing role %r — a shell keyword/garbage token, "
                 "not a workload. It mints server+client certs off the cluster CA for an "
                 "identity nobody audits (two `for <var> in ...` headers line-continued into one?)"
                 % role)
    # (b) no duplicates (a duplicate means two loops both claim the same role).
    dupes = {r for r in created if created.count(r) > 1}
    for role in sorted(dupes):
        bad += 1
        fail("[pki-roles]", "issuing role %r is written more than once by init-pki.sh" % role)

    # (c) every pki_int/issue/<role> the manifests reference must be created.
    referenced = set()
    for path in yaml_files(root):
        for d in docs_of(path):
            if d.get("kind") != "VaultDynamicSecret":
                continue
            p = (d.get("spec") or {}).get("path") or ""
            if p.startswith("pki_int/issue/"):
                referenced.add(p.split("/", 2)[2])
    missing = sorted(referenced - set(created) - PKI_ROLES_KNOWN_UNPROVISIONED)
    for role in missing:
        bad += 1
        fail("[pki-roles]",
             "a VaultDynamicSecret requests pki_int/issue/%s but vault-pki-init never creates "
             "that role — the Secret can never materialize" % role)
    if not bad:
        ok("[pki-roles]", "init-pki.sh creates %d well-formed issuing roles covering all %d "
                          "referenced pki_int/issue/* paths" % (len(created), len(referenced)))


# ── 7) *-mtls Secrets: every consumer has a provider ─────────────────────────
def check_mtls_secrets(root):
    provided = set()
    consumed = defaultdict(set)
    for dirpath, _dn, filenames in os.walk(root):
        defns = None
        kz = os.path.join(dirpath, "kustomization.yaml")
        if os.path.exists(kz):
            try:
                defns = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("namespace")
            except Exception:
                defns = None
        for name in filenames:
            if not name.endswith((".yaml", ".yml")):
                continue
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, root)
            for d in docs_of(path):
                meta = d.get("metadata") or {}
                ns = meta.get("namespace") or defns
                if d.get("kind") == "ExternalSecret":
                    target = ((d.get("spec") or {}).get("target") or {})
                    provided.add("%s.%s" % (target.get("name") or meta.get("name"), ns))
                elif d.get("kind") in WORKLOAD_KINDS:
                    dumped = dump_of(d)
                    for m in re.finditer(r"secretName:\s*([A-Za-z0-9._-]+)", dumped):
                        if m.group(1).endswith("-mtls"):
                            consumed["%s.%s" % (m.group(1), ns)].add(rel)
    bad = 0
    for key in sorted(consumed):
        if key in provided:
            continue
        bad += 1
        name, _, ns = key.rpartition(".")
        fail("[mtls-secret]",
             "workload(s) %s mount Secret %r in namespace %r but NO ExternalSecret targets it — "
             "the mount is `optional:`, so the pod starts happily WITHOUT TLS and nothing reports it"
             % (", ".join(sorted(consumed[key])), name, ns))
    if not bad:
        ok("[mtls-secret]", "all %d mounted *-mtls Secrets have an ExternalSecret provider "
                            "in the same namespace" % len(consumed))


# ── 8) SELinux MCS category uniqueness ───────────────────────────────────────
MCS_RE = re.compile(r'level:\s*"?(s0:c[0-9]+)"?')


def check_mcs(root):
    by_level = defaultdict(set)
    for path in yaml_files(root):
        rel = os.path.relpath(path, root)
        for d in docs_of(path):
            if d.get("kind") not in WORKLOAD_KINDS:
                continue
            name = (d.get("metadata") or {}).get("name")
            for m in MCS_RE.finditer(dump_of(d)):
                by_level[m.group(1)].add((name, rel))
    bad = 0
    for level in sorted(by_level, key=lambda x: int(x.split("c")[1])):
        workloads = {n for n, _ in by_level[level]}
        if len(workloads) < 2:
            continue
        if MCS_SHARED_OK.get(level) == workloads:
            continue
        bad += 1
        fail("[mcs]",
             "SELinux MCS category %s is claimed by %d DIFFERENT workloads (%s). docs/SECURITY.md "
             "§3: 'Each MCS category is unique — no two workloads may share one, so a compromised "
             "pod cannot read another's category-isolated volumes.'"
             % (level, len(workloads),
                "; ".join("%s (%s)" % (n, f) for n, f in sorted(by_level[level]))))
    if not bad:
        ok("[mcs]", "all %d SELinux MCS categories map to exactly one workload" % len(by_level))


# ── 9) ADR-32: every Postgres pod is isolated, and STAYS isolated ────────────
def check_db_isolation(root):
    """A DB pod needs BOTH halves or it has no isolation at all.

    k8s NetworkPolicy is additive with no deny: manifests/networkpolicy/
    tier-ingress.yaml admits the whole namespace (+ frontend + ingress) to every
    pod it selects, so a per-pod db-ingress policy only bites once tier-ingress
    STOPS selecting that pod via its `app NotIn [...]` term. Miss either half —
    mesh-bff-db shipped missing both — and the store is reachable on 5432 from
    every pod in the tier, straight past the BFF authz it sits behind.
    """
    dbs = {}
    per_pod = defaultdict(set)
    excluded = defaultdict(set)
    broad = set()
    for dirpath, _dn, filenames in os.walk(root):
        if os.sep + "charts" + os.sep in dirpath + os.sep:
            continue
        defns = None
        kz = os.path.join(dirpath, "kustomization.yaml")
        if os.path.exists(kz):
            try:
                defns = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("namespace")
            except Exception:
                defns = None
        for name in filenames:
            if not name.endswith((".yaml", ".yml")):
                continue
            path = os.path.join(dirpath, name)
            for d in docs_of(path):
                meta = d.get("metadata") or {}
                ns = meta.get("namespace") or defns
                kind = d.get("kind")
                if kind in ("Deployment", "StatefulSet"):
                    tpl = ((d.get("spec") or {}).get("template") or {})
                    labels = (tpl.get("metadata") or {}).get("labels") or {}
                    ports = [p.get("containerPort")
                             for c in ((tpl.get("spec") or {}).get("containers") or [])
                             for p in (c.get("ports") or [])]
                    if 5432 in ports and labels.get("app"):
                        dbs[(labels["app"], ns)] = os.path.relpath(path, root)
                elif kind == "NetworkPolicy":
                    spec = d.get("spec") or {}
                    # INGRESS-AXIS ONLY. Ingress and Egress are independent axes, so an
                    # Egress-only policy naming a DB pod proves NOTHING about who may
                    # dial its 5432 — counting one as "the per-pod policy" would report
                    # isolation that does not exist. Real files this bites:
                    # networkpolicy/db-egress.yaml selects all five backend DB pods on
                    # the Egress axis, and tier-egress.yaml carries its own `app NotIn`
                    # exclusion list which is deliberately NOT the ingress one.
                    # k8s defaulting when policyTypes is omitted: Ingress is always set,
                    # Egress only when egress rules are present.
                    ptypes = spec.get("policyTypes")
                    if ptypes is None:
                        ptypes = ["Ingress", "Egress"] if spec.get("egress") else ["Ingress"]
                    if "Ingress" not in ptypes:
                        continue
                    sel = spec.get("podSelector") or {}
                    ml = sel.get("matchLabels") or {}
                    me = sel.get("matchExpressions") or []
                    if ml.get("app"):
                        per_pod[ns].add(ml["app"])
                    if not ml and not me:
                        broad.add(ns)
                    for expr in me:
                        if expr.get("key") == "app" and expr.get("operator") == "NotIn":
                            excluded[ns] |= set(expr.get("values") or [])
                            broad.add(ns)
    bad = 0
    for (app, ns), rel in sorted(dbs.items()):
        if "%s.%s" % (app, ns) in DB_ISOLATION_KNOWN_GAPS:
            continue
        problems = []
        if app not in per_pod.get(ns, set()):
            problems.append("no per-pod db-ingress NetworkPolicy selects app=%s" % app)
        if ns in broad and app not in excluded.get(ns, set()):
            problems.append("not in the tier-ingress `app NotIn [...]` exclusion, so the broad "
                            "namespace+frontend policy re-admits it")
        if problems:
            bad += 1
            fail("[db-isolation]",
                 "Postgres workload %s (ns %s, %s) is not isolated: %s"
                 % (app, ns, rel, "; ".join(problems)))
    if not bad:
        ok("[db-isolation]", "all %d in-scope Postgres workloads have a per-pod INGRESS policy "
                             "AND are excluded from the broad tier policy (%d known gap(s) skipped)"
                             % (len(dbs) - len(DB_ISOLATION_KNOWN_GAPS),
                                len(DB_ISOLATION_KNOWN_GAPS)))


# ── 10) SERVICE-only internal ingest surfaces are not externally reachable ───
# gateway_route_access is Ant-matched and the DECIDING rule is the LONGEST
# matching url_pattern (hugmesh-gateway GatewayRouteAccessService.decide:
# longest match wins, explicit deny wins inside that set, and a path with NO
# matching pattern at all returns NO_RULE => the request is FORWARDED on the
# coarse authenticated() floor). So a `/bff/<tier>/**` tier floor SUBSUMES every
# `/bff/<tier>/internal/**` receiver beneath it, and an internal prefix that no
# row mentions is not "unroutable" — it is UNGOVERNED, which is weaker still.
#
# Three separate comments in this tree asserted such surfaces were "NOT routed
# here"; all three were matched by a live `**` route predicate. This check makes
# the assertion mechanical instead of editorial.
def _ant_match(pattern, path):
    """Minimal Spring AntPathMatcher subset: `**` spans segments, `*` does not."""
    pseg, tseg = pattern.split("/"), path.split("/")

    def walk(i, j):
        while i < len(pseg):
            if pseg[i] == "**":
                if i + 1 == len(pseg):
                    return True
                for k in range(j, len(tseg) + 1):
                    if walk(i + 1, k):
                        return True
                return False
            if j >= len(tseg):
                return False
            if pseg[i] != tseg[j] and "*" not in pseg[i]:
                return False
            if "*" in pseg[i] and pseg[i] != "*":
                return False        # partial globs unused in this seed
            i += 1
            j += 1
        return j == len(tseg)

    return walk(0, 0)


# Concrete probe paths for the SERVICE-only receivers. Each MUST be denied (or
# unreachable) through every gateway. Two sources feed this set:
#   (a) DISCOVERED — any in-cluster URL in the tree with an `internal` path
#       segment (that is how the meshbridge -> user-bff / mesh-bff legs are
#       declared), so a NEW internal receiver is covered the day it is wired; and
#   (b) DECLARED below — receivers configured from a base-URL + path in code, so
#       no full URL exists in a manifest to discover.
INTERNAL_SURFACES_DECLARED = {
    # admin-bff's internal API. SecurityConfig.java:208 permitAll()s the whole
    # prefix app-side (InternalTokenWebFilter is the only wall and it is inert
    # when app.internal.token is unset), and the gateway reaches it via the
    # /bff/** admin-bff catch-all.
    "/bff/internal/session/introspect",
    "/bff/internal/accounts/ensure",
}
INTERNAL_SEG_RE = re.compile(
    r"https?://[a-z0-9][a-z0-9.-]*\.svc\.cluster\.local(?::\d+)?(/[A-Za-z0-9_./{}-]*)")
ROW_FULL_RE = re.compile(
    r"^\s*\('([a-z0-9-]+)'\s*,\s*'([^']+)'\s*,\s*'([^']+)'\s*,\s*(true|false)\s*\)", re.M)


# ── 10) env secretKeyRef -> ExternalSecret KEY-level integrity + the MFA
#        factor-key posture pin ──────────────────────────────────────────────
# Two defect classes nothing else here sees:
#   a) a secretKeyRef whose Secret IS produced by an ExternalSecret but whose KEY
#      is not among the keys that ExternalSecret materializes. With the ref now
#      REQUIRED that typo is boot-blocking: kubelet holds the pod in
#      CreateContainerConfigError forever, and every static gate stayed green on
#      exactly this plant (key `factor-keyX`) before this check existed.
#      Effective keys are the target.template.data keys when a template is
#      present (the template REPLACES the default materialization — casdoor-db
#      declares data key `password` but templates `username`+`password`, and the
#      username ref is legitimate), else the data[].secretKey set; ExternalSecrets
#      using dataFrom are opaque to a static read and are skipped, counted.
#   b) the admin-bff APP_MFA_FACTOR_KEY ref regressing to `optional: true`. The
#      manifest arms APP_CASDOOR_MFA_ENABLED, so the factor key is load-bearing:
#      an absent Secret must surface at the Kubernetes layer, not as a booted pod
#      whose cipher is inert and whose TOTP enrolls silently refuse. Re-planting
#      `optional: true` passed every gate green before this check existed, and
#      docs/MFA-ROLLOUT.md §4.1 now documents the required posture — this pins it.
# Refs to Secret names NO ExternalSecret declares (vault-bootstrap, operator-
# provided oauth secrets, test-runner bootstrap) are legitimately out-of-band for
# a static read: they are COUNTED in the pass note, never silently skipped.
def check_secret_key_refs(root):
    declared = {}
    refs = []
    for dirpath, _dn, filenames in os.walk(root):
        defns = None
        kz = os.path.join(dirpath, "kustomization.yaml")
        if os.path.exists(kz):
            try:
                defns = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("namespace")
            except Exception:
                defns = None
        for name in filenames:
            if not name.endswith((".yaml", ".yml")):
                continue
            path = os.path.join(dirpath, name)
            rel = os.path.relpath(path, root)
            for d in docs_of(path):
                meta = d.get("metadata") or {}
                ns = meta.get("namespace") or defns
                if d.get("kind") == "ExternalSecret":
                    spec = d.get("spec") or {}
                    tgt = ((spec.get("target") or {}).get("name")) or meta.get("name")
                    tmpl = (((spec.get("target") or {}).get("template") or {}).get("data")) or {}
                    keys = set(tmpl) if tmpl else \
                        {e.get("secretKey") for e in (spec.get("data") or []) if isinstance(e, dict)} - {None}
                    declared[(tgt, ns)] = (keys, bool(spec.get("dataFrom")))
                def walk(o):
                    if isinstance(o, dict):
                        vf = o.get("valueFrom") or {}
                        if isinstance(vf, dict) and isinstance(vf.get("secretKeyRef"), dict) and "name" in o:
                            refs.append((rel, ns, o.get("name"), vf["secretKeyRef"]))
                        for v in o.values():
                            walk(v)
                    elif isinstance(o, list):
                        for i in o:
                            walk(i)
                walk(d)
    bad = out_of_band = opaque = 0
    factor_refs = []
    for rel, ns, env_name, ref in refs:
        rn, rk = ref.get("name"), ref.get("key")
        if env_name == "APP_MFA_FACTOR_KEY":
            factor_refs.append((rel, ns, ref))
        entry = declared.get((rn, ns))
        if entry is None:
            out_of_band += 1
            continue
        keys, has_datafrom = entry
        if has_datafrom:
            opaque += 1
            continue
        if rk not in keys:
            bad += 1
            fail("[secret-key]",
                 "%s env %s reads Secret %r key %r, but the ExternalSecret targeting it "
                 "materializes only %s — the key can NEVER exist; a non-optional ref "
                 "holds the pod in CreateContainerConfigError forever, an optional one "
                 "boots the pod without the value and nothing reports it"
                 % (rel, env_name, rn, rk, sorted(keys)))
    if not factor_refs:
        fail("[mfa-factor-key]",
             "no workload under specs/cluster carries an APP_MFA_FACTOR_KEY secretKeyRef at all — "
             "the posture pin below has nothing to hold, and admin-bff's armed MFA has no key source")
    for rel, ns, ref in factor_refs:
        problems = []
        if ref.get("name") != "admin-bff-mfa" or ref.get("key") != "factor-key":
            problems.append("must reference Secret admin-bff-mfa key factor-key, got %r/%r"
                            % (ref.get("name"), ref.get("key")))
        # Truthy-string tolerant: `optional: "true"` is not a bool to PyYAML, and while the
        # API server would reject the string at apply time, this gate must red on the INTENT
        # in the file rather than report a false 'REQUIRED (no optional:)' pass note.
        if ref.get("optional") in (True, "true", "True", "TRUE", "yes", "on", "1"):
            problems.append("carries `optional: true` — the manifest arms APP_CASDOOR_MFA_ENABLED, so "
                            "the required posture (docs/MFA-ROLLOUT.md §4.1) is what makes an absent "
                            "Secret a loud scheduling failure instead of a silently inert MFA cipher")
        if problems:
            fail("[mfa-factor-key]", "%s: %s" % (rel, "; ".join(problems)))
        else:
            ok("[mfa-factor-key]",
               "%s APP_MFA_FACTOR_KEY -> admin-bff-mfa/factor-key, REQUIRED (no optional:)" % rel)
    if not bad:
        ok("[secret-key]",
           "all %d env secretKeyRefs whose Secret an ExternalSecret declares read a key it "
           "actually materializes (%d out-of-band Secret name(s) not statically checkable, "
           "%d dataFrom-opaque)" % (len(refs) - out_of_band - opaque, out_of_band, opaque))


def check_internal_surfaces(root):
    probes = set(INTERNAL_SURFACES_DECLARED)
    for path in yaml_files(root):
        for m in INTERNAL_SEG_RE.finditer(text_of(path)):
            p = m.group(1)
            if "internal" in p.strip("/").split("/"):
                probes.add(p)
    schema = os.path.join(root, "manifests", "route-access", "initdb", "20-schema.sql")
    rows = []
    if os.path.exists(schema):
        for m in ROW_FULL_RE.finditer(open(schema, encoding="utf-8").read()):
            rows.append((m.group(1), m.group(2), m.group(4) == "true"))
    if not rows:
        fail("[internal-surface]", "could not parse any gateway_route_access row from %s" % schema)
        return

    bad = 0
    checked = 0
    for gw, routes in sorted(_gateways(root).items()):
        patterns = [r.get("path") for r in routes if isinstance(r, dict) and r.get("path")]
        gw_rows = [(p, a) for (g, p, a) in rows if g == gw]
        for probe in sorted(probes):
            if not any(_ant_match(pat, probe) for pat in patterns):
                continue          # this gateway does not route the surface at all
            checked += 1
            matching = [(p, a) for (p, a) in gw_rows if _ant_match(p, probe)]
            if not matching:
                bad += 1
                fail("[internal-surface]",
                     "%s routes the SERVICE-only surface %s but NO gateway_route_access row "
                     "matches it — decide() returns NO_RULE and the gateway FORWARDS it on the "
                     "coarse authenticated() floor. Add an explicit `allow=false` row."
                     % (gw, probe))
                continue
            best = max(len(p) for (p, _a) in matching)
            deciding = [(p, a) for (p, a) in matching if len(p) == best]
            if not any(a is False for (_p, a) in deciding):
                bad += 1
                fail("[internal-surface]",
                     "%s routes the SERVICE-only surface %s and its DECIDING (longest, %r) "
                     "route-access rule is an ALLOW — every holder of that role reaches the "
                     "internal receiver from outside. Add an explicit `allow=false` row at a "
                     "pattern at least as specific." % (gw, probe, deciding[0][0]))
    if not bad:
        ok("[internal-surface]",
           "all %d routed SERVICE-only internal surfaces are explicitly denied at their gateway "
           "(%d distinct probe paths)" % (checked, len(probes)))


# ── 11) embedded JSON inside ConfigMap/Secret values ─────────────────────────
# A ConfigMap key becomes a FILE at the mount point, so its value is a whole
# document in ANOTHER language that the consuming process — not Kubernetes —
# parses. Nothing above could see inside one: [yaml-parse] only proves the block
# scalar is a well-formed YAML *string*, which it is even when the JSON it
# carries is garbage, and kubectl/kustomize apply a ConfigMap without ever
# looking at its values.
#
# manifests/casdoor/init-data-configmap.yaml shipped that way: a botched #451
# merge concatenated the whole pre-rebrand `owner:` roles array in
# front of the rebranded one, leaving what had been the array's last element as
# an interior element with no trailing comma —
#     Expecting ',' delimiter: line 42 column 5 (char 4764)
# Casdoor imports init_data.json wholesale on boot, so the ENTIRE identity seed
# (the organization, every role including ROLE_IMAGE_BUILDER, every svc-* user)
# was silently skipped while the ConfigMap around it stayed perfectly valid YAML
# and this gate stayed green.
#
# GENERIC BY CONSTRUCTION: any key ending `.json`, in `data` or `stringData`, on
# any ConfigMap or Secret anywhere in the tree. There is no filename, key name
# or path list to extend — a ConfigMap added tomorrow is covered the day it
# lands. Values are NEVER echoed (only object, key and parse position), so a
# Secret's stringData cannot leak into a CI log.
EMBEDDED_JSON_SECTIONS = ("data", "stringData")


def _json_no_dup(pairs):
    """object_pairs_hook that REJECTS duplicate object keys.

    json.loads applies silent last-wins, the same failure mode DupKeyLoader
    exists for on the YAML side: two entries fused or pasted together parse
    cleanly and one of them just disappears from what the consumer reads.
    """
    seen = {}
    for key, value in pairs:
        if key in seen:
            raise ValueError("duplicate object key %r" % key)
        seen[key] = value
    return seen


def check_embedded_json(root):
    scanned = parse_bad = dup_bad = 0
    for path in yaml_files(root):
        rel = os.path.relpath(path, root)
        for d in docs_of(path):
            if d.get("kind") not in ("ConfigMap", "Secret"):
                continue
            name = (d.get("metadata") or {}).get("name") or "<unnamed>"
            for section in EMBEDDED_JSON_SECTIONS:
                values = d.get(section)
                if not isinstance(values, dict):
                    continue
                for key in sorted(values):
                    value = values[key]
                    if not key.endswith(".json") or not isinstance(value, str):
                        continue
                    scanned += 1
                    where = "%s %s/%s %s[%r]" % (rel, d.get("kind"), name, section, key)
                    try:
                        json.loads(value)
                    except ValueError as exc:
                        parse_bad += 1
                        fail("[json-parse]",
                             "%s is NOT valid JSON: %s. That value is a FILE at the mount "
                             "point and the consumer parses it whole, so an unparseable "
                             "document means the consumer reads NOTHING from it — which "
                             "is how the Casdoor seed silently lost its entire identity "
                             "import. The ConfigMap around it is valid YAML, which is why "
                             "[yaml-parse] cannot see this."
                             % (where, str(exc).replace("\n", " ")[:200]))
                        continue
                    try:
                        json.loads(value, object_pairs_hook=_json_no_dup)
                    except ValueError as exc:
                        dup_bad += 1
                        fail("[json-duplicate-key]",
                             "%s parses but has a %s — JSON is silently last-wins, so the "
                             "earlier entry is dropped from what the consumer reads and "
                             "nothing reports it (two objects pasted together by a merge?)"
                             % (where, str(exc).replace("\n", " ")[:200]))
    if not parse_bad:
        ok("[json-parse]",
           "all %d embedded *.json values in ConfigMap/Secret data parse" % scanned)
    if not dup_bad:
        ok("[json-duplicate-key]",
           "no duplicate object key in %d embedded *.json values" % scanned)


# ── 12) Velero backup encryption + recurring-schedule darkness ───────────────
# Two pins for the cloud-backups leg (docs/CLOUD-BACKUPS.md):
#   a) [velero-repo-credentials] — Velero keys every kopia backup repository from
#      the Secret velero-repo-credentials (key repository-password) in its
#      install namespace, and when that Secret is absent at first-repo time it
#      CREATES it itself with upstream's WELL-KNOWN static default
#      ("static-passw0rd", pkg/repository/keys). The ExternalSecret templating it
#      from Vault (secret/hugmesh/velero property repo_password) is what makes
#      "encrypted backups" honest: drop it — or typo the key/property — and every
#      repo is keyed by a password published in Velero's source while the whole
#      tree still applies green.
#   b) [velero-schedule-dark] — the recurring-schedule template must STAY dark:
#      never an active resource of manifests/velero/kustomization.yaml AND
#      paused: true inside the file (the feature's double-gate contract). An
#      active or unpaused Schedule silently starts real backups on a cluster
#      whose superadmin only opted into installing the engine.
def check_hpa_replicas(root):
    """A Deployment an HPA scales must NOT pin spec.replicas.

    Both write the same field, so pinning it makes GitOps and the autoscaler
    fight in a loop that never converges: the HPA scales to minReplicas, ArgoCD
    reads that as drift and writes the manifest value back, the HPA scales up
    again. Measured on kind 2026-08-22 — seven Deployments sat at generation
    ~950-964 after 38 hours (a rewrite every ~2.4 minutes) and their
    Applications never left OutOfSync. It is silent: every pod is Running and
    healthy, so nothing looks wrong except a sync status that will not clear.

    Checked as a PAIR, never by reading replicas alone: `replicas: 1` is
    perfectly correct on a Deployment with no HPA, and that is most of them.
    """
    scaled = {}
    for path in yaml_files(root):
        for doc in docs_of(path):
            if not isinstance(doc, dict) or doc.get("kind") != "HorizontalPodAutoscaler":
                continue
            tgt = (doc.get("spec") or {}).get("scaleTargetRef") or {}
            ns = (doc.get("metadata") or {}).get("namespace")
            scaled[(ns, tgt.get("kind"), tgt.get("name"))] = os.path.relpath(path, root)

    checked = 0
    for path in yaml_files(root):
        for doc in docs_of(path):
            if not isinstance(doc, dict) or doc.get("kind") != "Deployment":
                continue
            meta = doc.get("metadata") or {}
            key = (meta.get("namespace"), "Deployment", meta.get("name"))
            if key not in scaled:
                continue
            checked += 1
            if (doc.get("spec") or {}).get("replicas") is not None:
                fail("[hpa-replicas]",
                     "%s: Deployment %s/%s pins spec.replicas=%s while the HPA in %s "
                     "scales it (minReplicas=%s). Both write that field, so ArgoCD and "
                     "the autoscaler will overwrite each other forever and the "
                     "Application never reaches Synced. Delete the replicas key — the "
                     "HPA owns it."
                     % (os.path.relpath(path, root), meta.get("namespace"),
                        meta.get("name"), doc["spec"]["replicas"], scaled[key],
                        _hpa_min(root, key)))
    if scaled and not checked:
        fail("[hpa-replicas]",
             "%d HorizontalPodAutoscaler(s) name a scale target, but no Deployment "
             "matched any of them — the pairing lookup found nothing and this check "
             "proved nothing. A namespace or name key has drifted." % len(scaled))
    elif checked:
        ok("[hpa-replicas]",
           "%d HPA-scaled Deployment(s) leave spec.replicas to the autoscaler" % checked)


def check_games_origin(root):
    """The matrix-ui Deployment must STATE the chat3d games origin, and it must be
    the host the games portal Ingress really serves (hugmesh-generator#470).

    chat3d-bridge.ts reads `__HUG_GAMES_URL__` and otherwise silently falls back to
    its built-in default, so nothing in the cluster manifests said which origin the
    deployed matrix remote iframes. The manifest now declares it as the env
    `HUG_GAMES_URL` on hugmesh-matrix-ui. Two defects are checked, as a PAIR:
    the env is absent, or it names a host other than the games portal Ingress's
    `host:` (so an edit of one without the other in the repo tree is caught).

    Conditioned on apps/50-games.yaml, the file the builders' optional-service gate
    `rm -f`s when games is not selected: with no games Application there is no
    games origin to state. Once games IS present, a missing Deployment or route is
    a FAILURE, never a pass over an empty set.

    This proves only that the repo-tree manifest declares the origin consistently.
    It does not prove the browser receives it (that needs an image-side consumer),
    and it cannot see a build-time rewrite: the stage4 builders rewrite the portal
    Ingress for a custom GAMES_DOMAIN in the baked tree, while ArgoCD serves this
    Deployment from git, so the live env is not moved by that rewrite.
    """
    check = "[games-origin]"
    if not os.path.isfile(os.path.join(root, "apps", "50-games.yaml")):
        ok(check, "apps/50-games.yaml absent: this profile does not install games, "
                  "no games origin required")
        return
    ingress = os.path.join(root, "manifests", "games-portal", "ingress.yaml")
    hosts = sorted({rule.get("host") for doc in docs_of(ingress)
                    if doc.get("kind") == "Ingress"
                    for rule in ((doc.get("spec") or {}).get("rules") or [])
                    if rule.get("host")}) if os.path.isfile(ingress) else []
    if len(hosts) != 1:
        fail(check, "apps/50-games.yaml is present but manifests/games-portal/ingress.yaml "
                    "carries %d distinct host(s) (%s); the games origin cannot be "
                    "checked against anything" % (len(hosts), hosts))
        return
    route_host = hosts[0]
    found = []
    for path in yaml_files(root):
        for doc in docs_of(path):
            meta = doc.get("metadata") or {}
            if doc.get("kind") == "Deployment" and meta.get("name") == "hugmesh-matrix-ui":
                found.append((path, doc))
    if len(found) != 1:
        fail(check, "apps/50-games.yaml is present but %d Deployment(s) named "
                    "hugmesh-matrix-ui were found (want exactly 1)" % len(found))
        return
    # The host shell is the document every remote runs under, so its
    # HUG_GAMES_URL is the one the 3D chat room reads (and the CSP frame-src
    # admits). Both Deployments must state the same origin as the portal.
    found += [(p, d) for p in yaml_files(root) for d in docs_of(p)
              if d.get("kind") == "Deployment"
              and (d.get("metadata") or {}).get("name") == "hugmesh-host-shell"]
    if len(found) != 2:
        fail(check, "apps/50-games.yaml is present but %d Deployment(s) named "
                    "hugmesh-host-shell were found (want exactly 1)" % (len(found) - 1))
        return
    want = "https://%s" % route_host
    for path, doc in found:
        rel = os.path.relpath(path, root)
        name = (doc.get("metadata") or {}).get("name")
        containers = (((doc.get("spec") or {}).get("template") or {}).get("spec") or {}).get("containers") or []
        values = [e.get("value") for c in containers for e in (c.get("env") or [])
                  if isinstance(e, dict) and e.get("name") == "HUG_GAMES_URL"]
        if not values:
            fail(check, "%s: %s carries no HUG_GAMES_URL env while "
                        "apps/50-games.yaml installs games, so the chat3d games origin is "
                        "left to the app's built-in default instead of stated here" % (rel, name))
            return
        for v in values:
            if v != want:
                fail(check, "%s: %s HUG_GAMES_URL=%r but the games portal Ingress serves "
                            "host %r (want exactly %r)" % (rel, name, v, route_host, want))
                return
    ok(check, "hugmesh-matrix-ui and hugmesh-host-shell HUG_GAMES_URL == https://%s, "
              "the games portal Ingress host" % route_host)


def _hpa_min(root, key):
    for path in yaml_files(root):
        for doc in docs_of(path):
            if not isinstance(doc, dict) or doc.get("kind") != "HorizontalPodAutoscaler":
                continue
            tgt = (doc.get("spec") or {}).get("scaleTargetRef") or {}
            if ((doc.get("metadata") or {}).get("namespace"), tgt.get("kind"),
                    tgt.get("name")) == key:
                return (doc.get("spec") or {}).get("minReplicas")
    return "?"


def check_velero_backups(root):
    # a) the repo-password ExternalSecret
    found = None
    for path in yaml_files(root):
        for d in docs_of(path):
            if d.get("kind") != "ExternalSecret":
                continue
            meta = d.get("metadata") or {}
            spec = d.get("spec") or {}
            tgt = ((spec.get("target") or {}).get("name")) or meta.get("name")
            if tgt == "velero-repo-credentials" and meta.get("namespace") == "velero":
                found = (os.path.relpath(path, root), spec)
    if found is None:
        fail("[velero-repo-credentials]",
             "no ExternalSecret targets Secret 'velero-repo-credentials' in namespace 'velero' — "
             "Velero then creates that Secret itself with upstream's WELL-KNOWN static default "
             "password ('static-passw0rd'), so every kopia backup repository is 'encrypted' with "
             "a password published in Velero's source (docs/CLOUD-BACKUPS.md)")
    else:
        rel, spec = found
        entries = [e for e in (spec.get("data") or [])
                   if isinstance(e, dict) and e.get("secretKey") == "repository-password"]
        if not entries:
            fail("[velero-repo-credentials]",
                 "%s: the velero-repo-credentials ExternalSecret materializes no "
                 "'repository-password' key — Velero reads EXACTLY that key name; anything else "
                 "leaves the repo password on upstream's static default" % rel)
        else:
            rr = entries[0].get("remoteRef") or {}
            if rr.get("key") != "hugmesh/velero" or rr.get("property") != "repo_password":
                fail("[velero-repo-credentials]",
                     "%s: repository-password is sourced from Vault %r property %r instead of "
                     "hugmesh/velero property repo_password — the property gen-cluster-secrets.sh "
                     "seeds. ESO can never sync it, the Secret never materializes, and kopia "
                     "falls back to the well-known default" % (rel, rr.get("key"), rr.get("property")))
            else:
                ok("[velero-repo-credentials]",
                   "%s templates velero/velero-repo-credentials key repository-password from "
                   "Vault hugmesh/velero property repo_password" % rel)

    # b) recurring-schedule darkness
    tmpl = os.path.join(root, "manifests", "velero", "schedule-template.yaml")
    kz = os.path.join(root, "manifests", "velero", "kustomization.yaml")
    bad = False
    sched_docs = docs_of(tmpl) if os.path.exists(tmpl) else []
    if not any(d.get("kind") == "Schedule" for d in sched_docs):
        fail("[velero-schedule-dark]",
             "manifests/velero/schedule-template.yaml is missing or carries no velero.io Schedule "
             "document — the darkness pin has nothing to hold (renamed/emptied file? the "
             "kustomization comment + docs/CLOUD-BACKUPS.md 'Recurring schedules' still point here)")
        bad = True
    else:
        for d in sched_docs:
            if d.get("kind") == "Schedule" and (d.get("spec") or {}).get("paused") is not True:
                fail("[velero-schedule-dark]",
                     "manifests/velero/schedule-template.yaml Schedule %r is not `paused: true` — "
                     "gate 2 of the double-dark contract: an operator who uncomments the "
                     "kustomization resource line must still get ZERO backups until an explicit "
                     "unpause (docs/CLOUD-BACKUPS.md 'Recurring schedules')"
                     % ((d.get("metadata") or {}).get("name"),))
                bad = True
    try:
        resources = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("resources") or []
    except Exception as exc:
        fail("[velero-schedule-dark]", "could not read %s: %s" % (kz, exc))
        resources, bad = [], True
    for r in resources:
        for d in docs_of(os.path.join(root, "manifests", "velero", r)):
            if d.get("kind") == "Schedule":
                bad = True
                fail("[velero-schedule-dark]",
                     "manifests/velero/kustomization.yaml ACTIVELY applies %s carrying Velero "
                     "Schedule %r — the recurring-schedule template ships DARK (commented "
                     "resource line); wiring it in is a deliberate live-cluster superadmin "
                     "opt-in, never a default (docs/CLOUD-BACKUPS.md 'Recurring schedules')"
                     % (r, (d.get("metadata") or {}).get("name")))
    if not bad:
        ok("[velero-schedule-dark]",
           "schedule-template.yaml stays dark: paused: true and not an active kustomization resource")


# ── 14) federated REMOTE surfaces: descriptor -> Service -> Deployment -> Application
#        -> gateway route -> route-access, as ONE derived chain ──────────────────
# WHY (observed 2026-08-26). The superadmin Service Catalog console shipped with
# FOUR of its five links present and the middle one missing. A federation
# descriptor named a Service. A gateway route forwarded to that Service. A
# route-access row gated its path ROLE_SUPERADMIN. docs/SECURITY.md reserved its
# ServiceAccount and MCS category. There was no Deployment and no Service — the
# chain ended in nothing, and every request to the console 503'd at the gateway.
#
# Nothing caught it because each artefact only ever asserted its own half. Worse,
# the ONE check that could have (route-service) had been taught to EXEMPT this
# exact Service with a rationale — "rendered by the service-catalog-builder
# ApplicationSet (apps/54)" — in which apps/54 is not an ApplicationSet and its
# kustomization renders a Namespace and a NetworkPolicy. The gate ran, passed, and
# counted the route as resolved.
#
# So this check walks the WHOLE chain from the descriptor outward and requires each
# link to exist and to AGREE. Everything is derived from the descriptor's own
# fields — rename its remoteEntry host or change its mountAt and every downstream
# assertion follows it. Nothing here is a restatement of a literal that also
# appears in the manifests.
#
# It also pins the strip-prefix, which is the OTHER silent failure on this path and
# the one that looks like success: see check_remote_strip_prefix below.
FEDERATION_DESCRIPTOR_KIND = "FederationModuleRegistration"
REMOTE_ENTRY_RE = re.compile(
    r"^https?://([a-z0-9][a-z0-9.-]*?)\.([a-z0-9][a-z0-9-]*)\.svc\.cluster\.local"
    r"(?::(\d+))?(/.*)?$")


def _service_index(root):
    """-> {"<name>.<ns>": (relpath, service-doc)} for every Service in the tree."""
    out = {}
    for dirpath, _dn, filenames in os.walk(root):
        defns = None
        kz = os.path.join(dirpath, "kustomization.yaml")
        if os.path.exists(kz):
            try:
                defns = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("namespace")
            except Exception:
                defns = None
        for name in sorted(filenames):
            if not name.endswith((".yaml", ".yml")):
                continue
            path = os.path.join(dirpath, name)
            for d in docs_of(path):
                if d.get("kind") != "Service":
                    continue
                m = d.get("metadata") or {}
                out["%s.%s" % (m.get("name"), m.get("namespace") or defns)] = \
                    (os.path.relpath(path, root), d)
    return out


def _workload_index(root):
    """-> [(relpath, ns, doc)] for every Deployment/StatefulSet/DaemonSet in the tree."""
    out = []
    for dirpath, _dn, filenames in os.walk(root):
        defns = None
        kz = os.path.join(dirpath, "kustomization.yaml")
        if os.path.exists(kz):
            try:
                defns = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("namespace")
            except Exception:
                defns = None
        for name in sorted(filenames):
            if not name.endswith((".yaml", ".yml")):
                continue
            path = os.path.join(dirpath, name)
            for d in docs_of(path):
                if d.get("kind") not in ("Deployment", "StatefulSet", "DaemonSet"):
                    continue
                out.append((os.path.relpath(path, root),
                            (d.get("metadata") or {}).get("namespace") or defns, d))
    return out


def _application_source_paths(root):
    """-> {source.path: relpath} over every Application/ApplicationSet in the tree.

    Both the plain `spec.source.path` and an ApplicationSet's
    `spec.template.spec.source.path` count: either one makes ArgoCD sync that
    directory. A manifest directory NO Application names is not deployed at all,
    however correct its contents are."""
    out = {}
    for path in yaml_files(root):
        rel = os.path.relpath(path, root)
        for d in docs_of(path):
            if d.get("kind") not in ("Application", "ApplicationSet"):
                continue
            spec = d.get("spec") or {}
            candidates = [(spec.get("source") or {}).get("path"),
                          (((spec.get("template") or {}).get("spec") or {})
                           .get("source") or {}).get("path")]
            for src in (spec.get("sources") or []):
                if isinstance(src, dict):
                    candidates.append(src.get("path"))
            for c in candidates:
                if isinstance(c, str) and c:
                    out.setdefault(c.rstrip("/"), rel)
    return out


def _federation_descriptors(root):
    out = []
    for path in yaml_files(root):
        for d in docs_of(path):
            if d.get("kind") == FEDERATION_DESCRIPTOR_KIND:
                out.append((os.path.relpath(path, root), d))
    return out


def _route_by_target(root):
    """-> {"<svc>.<ns>": [(gateway, route-dict)]} for in-cluster gateway routes."""
    out = defaultdict(list)
    for gw, routes in sorted(_gateways(root).items()):
        for r in routes:
            if not isinstance(r, dict):
                continue
            m = URI_RE.match(r.get("uri") or "")
            if not m:
                continue
            out["%s.%s" % (m.group(1), m.group(2))].append((gw, r))
    return out


def check_federation_remotes(root):
    descriptors = _federation_descriptors(root)
    if not descriptors:
        fail("[federation-remote]",
             "no %s document exists anywhere under specs/cluster — this check derives "
             "EVERY assertion from those descriptors, so with none present it proves "
             "nothing at all. If the descriptor kind was renamed, rename it here too; "
             "do not let the check go quietly vacuous." % FEDERATION_DESCRIPTOR_KIND)
        return

    services = _service_index(root)
    workloads = _workload_index(root)
    app_paths = _application_source_paths(root)
    routes_by_target = _route_by_target(root)
    schema = os.path.join(root, "manifests", "route-access", "initdb", "20-schema.sql")
    # COMMENT-STRIPPED on the way in, and the row is anchored at line start in
    # step (e) below. Both halves matter: a row that has been commented out is
    # not seeded, and a check that reads raw text would accept
    #   -- DISABLED ('<gw>', '/superadmin/service-catalog/**', ...
    # as proof of the very row whose absence it exists to report.
    schema_text = (sql_without_comments(open(schema, encoding="utf-8").read())
                   if os.path.exists(schema) else "")

    bad = 0
    for rel, doc in descriptors:
        name = (doc.get("metadata") or {}).get("name") or "<unnamed>"
        spec = doc.get("spec") or {}
        entry = spec.get("remoteEntry") or ""
        mount = spec.get("mountAt") or ""
        m = REMOTE_ENTRY_RE.match(entry)
        if not m:
            bad += 1
            fail("[federation-remote]",
                 "%s: descriptor %r has remoteEntry %r, which is not an in-cluster "
                 "<service>.<namespace>.svc.cluster.local URL — the host's "
                 "loadRemoteModule has no resolvable bundle root and nothing below "
                 "can be derived from it" % (rel, name, entry))
            continue
        svc, ns, port = m.group(1), m.group(2), int(m.group(3) or 80)
        key = "%s.%s" % (svc, ns)

        # (a) the Service the descriptor points at must exist, on the stated port.
        if key not in services:
            bad += 1
            fail("[federation-remote]",
                 "%s: descriptor %r points remoteEntry at %s, but NO Service %r exists "
                 "in namespace %r. The gateway route in front of it then resolves to "
                 "nothing and the console is a 503 — which is exactly what shipped."
                 % (rel, name, entry, svc, ns))
            continue
        svc_rel, svc_doc = services[key]
        ports = [(p or {}).get("port") for p in ((svc_doc.get("spec") or {}).get("ports") or [])]
        if port not in ports:
            bad += 1
            fail("[federation-remote]",
                 "%s: descriptor %r fetches remoteEntry on port %d, but Service %s (%s) "
                 "exposes %s. The federation manifest hands that URL straight to the "
                 "browser's loadRemoteModule, so a port the Service does not serve is a "
                 "connection refused at runtime, not a config warning."
                 % (rel, name, port, key, svc_rel, ports))

        # (b) something must actually BACK that Service.
        selector = (svc_doc.get("spec") or {}).get("selector") or {}
        backing = []
        for wl_rel, wl_ns, wl in workloads:
            if wl_ns != ns or not selector:
                continue
            labels = (((wl.get("spec") or {}).get("template") or {})
                      .get("metadata") or {}).get("labels") or {}
            if all(labels.get(k) == v for k, v in selector.items()):
                backing.append((wl_rel, wl))
        if not backing:
            bad += 1
            fail("[federation-remote]",
                 "%s: descriptor %r resolves to Service %s (%s) but NO Deployment/"
                 "StatefulSet/DaemonSet in %r carries labels matching its selector %s "
                 "— a Service with no endpoints answers every request with a connection "
                 "refused, and looks perfectly healthy in `kubectl get svc`."
                 % (rel, name, key, svc_rel, ns, selector))
        else:
            # (c) …and the directory holding it must be synced by an Application.
            wl_rel = backing[0][0]
            manifest_dir = "specs/cluster/" + os.path.dirname(wl_rel)
            if manifest_dir not in app_paths:
                bad += 1
                fail("[federation-remote]",
                     "%s: descriptor %r is backed by %s, but NO Application/ApplicationSet "
                     "names %r as a source.path — ArgoCD never applies that directory, so "
                     "the Deployment exists in git and nowhere else. Correct YAML that "
                     "nothing syncs is indistinguishable from no YAML at all."
                     % (rel, name, wl_rel, manifest_dir))

        # (d) a gateway must route the descriptor's mountAt to that Service.
        if not mount:
            bad += 1
            fail("[federation-remote]",
                 "%s: descriptor %r declares no mountAt — the host has no path to mount "
                 "the remote at and no route can be checked against it" % (rel, name))
            continue
        want_path = mount.rstrip("/") + "/**"
        hits = [(gw, r) for (gw, r) in routes_by_target.get(key, [])
                if want_path in [p.strip() for p in (r.get("path") or "").split(",")]]
        if not hits:
            others = ["%s:%s" % (gw, r.get("path")) for (gw, r) in routes_by_target.get(key, [])]
            bad += 1
            fail("[federation-remote]",
                 "%s: descriptor %r mounts at %r, so some gateway must route %r to "
                 "Service %s. None does (routes to that Service: %s). The host shell "
                 "would resolve the module and then fetch its bundles from a path the "
                 "gateway does not forward."
                 % (rel, name, mount, want_path, key, others or "none"))
            continue

        # (e) …and the route-access seed must gate that same pattern on that gateway.
        for gw, _r in hits:
            if not re.search(r"^\s*\(\s*'%s'\s*,\s*'%s'\s*,"
                             % (re.escape(gw), re.escape(want_path)),
                             schema_text, re.M):
                bad += 1
                fail("[federation-remote]",
                     "%s: gateway %s routes the remote's mountAt %r but 20-schema.sql "
                     "seeds NO gateway_route_access row for that (gateway, pattern) pair. "
                     "decide() returns NO_RULE and the gateway forwards on the coarse "
                     "authenticated() floor — an internal/superadmin remote served to any "
                     "logged-in user." % (rel, gw, want_path))
    if not bad:
        ok("[federation-remote]",
           "all %d federation remote descriptor(s) resolve end to end: Service + backing "
           "workload + syncing Application + gateway route at mountAt + route-access row"
           % len(descriptors))


# ── 15) a federated remote's gateway route MUST strip its own path prefix ────
# THE FAILURE THIS CATCHES IS A BLANK PAGE, NOT A 404 — which is why it survives
# review. Every one of these remotes is a standalone nginx image built with
# `<base href="/">` and an SPA `try_files $uri $uri/ /index.html` fallback. Under a
# route that does NOT strip its prefix, a request for
# /superadmin/service-catalog/remoteEntry.json reaches the container as that literal
# path, matches no file, and the fallback returns index.html — HTTP 200,
# Content-Type text/html. Native federation feeds that HTML to JSON.parse and dies
# on `Unexpected token '<'`. Pod Ready, gateway logging 200s, empty <body>.
#
# apps/20-gateway-fe.yaml carried exactly this on EVERY micro-frontend remote for
# years (its route block records the fix: adding StripPrefix made
# GET .../remoteEntry.json return the real federation manifest instead of
# index.html), and apps/22-gateway-superadmin.yaml then shipped the superadmin
# console's route with the same omission.
#
# ── DISCOVERY, AND WHY IT WAS WIDENED (2026-08-26, review finding) ───────────
# The first cut discovered a "remote" two ways: a Service a FederationModuleRegistration
# descriptor names as a remoteEntry host, or a workload whose HTTP probe path ends in
# /remoteEntry.json. MEASURED, that is 1 descriptor and 2 probing workloads
# (character-forge, character-studio) in the whole tree — and the OTHER EIGHT
# micro-frontend routes on apps/20-gateway-fe.yaml (matrix-ui, mastodon-ui, forum-ui,
# login-ui, admin-ui, mod-ui, user-ui, api-docs) name remoteEntry.json only in header
# COMMENTS. They were invisible. A reviewer deleted the StripPrefix filter from
# /admin/** and /social/matrix/** — the exact shipped defect class, on the exact
# gateway the fix commit called out — and this check still printed a pass. The
# comment that claimed "add a remote tomorrow and it is covered" was false for the
# MAJORITY in-repo shape.
#
# So discovery is now the TIER, not the two lucky members of it: every gateway route
# whose target Service lives in a namespace where a descriptor/probe DID find a
# bundle root is a micro-frontend route and must account for its own prefix. The tier
# namespace set is still derived (from the descriptors/probes), never written down.
#
# Two routes in that tier legitimately do NOT strip, and BOTH exclusions are derived
# from the tree rather than listed:
#
#   apex-served — the same Service is also the target of that gateway's `/**` route.
#     A container answering the site root is the HOST SHELL: it is mounted at `/`,
#     its router owns the whole path, and stripping would eat the deep link it needs.
#     (This is what apps/20's `remote-deeplink-to-host-shell` route is.)
#   self-served prefix — the backing workload's own directory ships an nginx config
#     declaring a `location` under the route's first path segment, i.e. the container
#     really does serve that prefix. manifests/remote-fragment/nginx.conf serves
#     content-addressed bundles at /_fragments/<slug>/<hash>/…, so its /_fragments/**
#     route must NOT strip. Delete those location blocks and this check turns red —
#     it is reading the evidence, not trusting a name.
#
# Everything else in the tier is strip-checked, and the REQUIRED count is the segment
# depth of the route's own path. Both exclusions are PRINTED by name on the pass line:
# a skip nobody can see is how this check went vacuous the first time.
def _remote_bundle_services(root):
    """-> {"<svc>.<ns>": why} for Services PROVEN to serve a federation bundle root.

    Descriptor-named or probe-proven only. This is the SEED that derives the tier
    namespace set below; it is deliberately not the whole answer (see the header).
    """
    out = {}
    services = _service_index(root)
    for rel, doc in _federation_descriptors(root):
        m = REMOTE_ENTRY_RE.match((doc.get("spec") or {}).get("remoteEntry") or "")
        if m:
            out["%s.%s" % (m.group(1), m.group(2))] = \
                "named as a remoteEntry host by %s" % rel
    for wl_rel, wl_ns, wl in _workload_index(root):
        probes = re.findall(r"path:\s*(\S*/remoteEntry\.json)", dump_of(wl))
        if not probes:
            continue
        labels = (((wl.get("spec") or {}).get("template") or {})
                  .get("metadata") or {}).get("labels") or {}
        for key, (_svc_rel, svc_doc) in services.items():
            if not key.endswith("." + str(wl_ns)):
                continue
            sel = (svc_doc.get("spec") or {}).get("selector") or {}
            if sel and all(labels.get(k) == v for k, v in sel.items()):
                out.setdefault(key, "backing workload %s probes %s" % (wl_rel, probes[0]))
    return out


def _backing_workload(root, key, services, workloads):
    """-> (relpath, doc) of the workload whose pod labels match Service `key`."""
    if key not in services:
        return None
    sel = ((services[key][1].get("spec") or {}).get("selector") or {})
    if not sel:
        return None
    ns = key.split(".", 1)[1]
    for wl_rel, wl_ns, wl in workloads:
        if wl_ns != ns:
            continue
        labels = (((wl.get("spec") or {}).get("template") or {})
                  .get("metadata") or {}).get("labels") or {}
        if all(labels.get(k) == v for k, v in sel.items()):
            return (wl_rel, wl)
    return None


_LOCATION_RE = re.compile(r"^\s*location\s+([^{\n]+)\{", re.M)


def _self_served_prefixes(root, wl_rel):
    """-> set of URL prefixes an in-tree nginx config beside the workload declares.

    Only real evidence counts: the files are read out of the workload's OWN manifest
    directory (where a ConfigMap-generated nginx.conf lives), never inferred from a
    name. A container whose config has `location /_fragments/` genuinely serves that
    prefix and must be handed the unstripped path.
    """
    prefixes = set()
    d = os.path.dirname(os.path.join(root, wl_rel))
    if not os.path.isdir(d):
        return prefixes
    for name in sorted(os.listdir(d)):
        path = os.path.join(d, name)
        if not os.path.isfile(path):
            continue
        try:
            text = text_of(path)
        except Exception:
            continue
        for blob in _LOCATION_RE.findall(text):
            for pref in re.findall(r"\^?(/[A-Za-z0-9_.\-/]*)", blob):
                if len(pref) > 1:
                    prefixes.add(pref.rstrip("/") or "/")
    return prefixes


def _tier_routes(root):
    """Classify every gateway route into the micro-frontend tier.

    -> (strip_checked, apex_served, self_served, remotes, tier_ns)
    where strip_checked is [(gw, route, path, depth, svc_key, wl_rel)] and the two
    skip lists are human-readable strings, printed by name on the pass line.
    """
    remotes = _remote_bundle_services(root)
    tier_ns = {k.split(".", 1)[1] for k in remotes}
    services = _service_index(root)
    workloads = _workload_index(root)

    # A Service this gateway also serves at the apex `/**` is the host shell.
    apex = set()
    for gw, routes in sorted(_gateways(root).items()):
        for r in routes:
            if not isinstance(r, dict):
                continue
            m = URI_RE.match(r.get("uri") or "")
            if not m:
                continue
            for raw in (r.get("path") or "").split(","):
                if raw.strip() in ("/**", "/*", "/"):
                    apex.add((gw, "%s.%s" % (m.group(1), m.group(2))))

    strip_checked, apex_served, self_served = [], [], []
    for gw, routes in sorted(_gateways(root).items()):
        for r in routes:
            if not isinstance(r, dict):
                continue
            m = URI_RE.match(r.get("uri") or "")
            if not m:
                continue
            key = "%s.%s" % (m.group(1), m.group(2))
            if key not in remotes and m.group(2) not in tier_ns:
                continue
            back = _backing_workload(root, key, services, workloads)
            wl_rel = back[0] if back else None
            for raw in (r.get("path") or "").split(","):
                path = raw.strip()
                if not path.endswith("/**"):
                    continue
                segs = [seg for seg in path[:-3].split("/") if seg]
                if not segs:
                    continue                       # the apex route itself
                if (gw, key) in apex:
                    apex_served.append("%s %s -> %s" % (gw, path, key))
                    continue
                served = _self_served_prefixes(root, wl_rel) if wl_rel else set()
                own = "/" + segs[0]
                if any(p.startswith(own) for p in served):
                    self_served.append("%s %s -> %s (its own nginx config declares "
                                       "location %s)" % (gw, path, key, own))
                    continue
                strip_checked.append((gw, r, path, len(segs), key, wl_rel))
    return strip_checked, apex_served, self_served, remotes, tier_ns


def check_remote_strip_prefix(root):
    strip_checked, apex_served, self_served, remotes, tier_ns = _tier_routes(root)
    if not remotes:
        fail("[remote-strip-prefix]",
             "found ZERO federation-remote bundle Services — neither a descriptor "
             "remoteEntry host nor a workload probing /remoteEntry.json. Both discovery "
             "routes have gone stale, so the micro-frontend tier cannot be derived, this "
             "check has nothing to assert, and it must not report a pass.")
        return
    bad = 0
    for gw, r, path, depth, key, _wl_rel in strip_checked:
        filters = [str(f) for f in (r.get("filters") or [])]
        strips = [f for f in filters if f.startswith("StripPrefix=")]
        why = remotes.get(key, "in the micro-frontend tier namespace %r, which %s"
                               % (key.split(".", 1)[1],
                                  "a federation descriptor/probe identifies as a "
                                  "bundle-root tier"))
        if not strips:
            bad += 1
            fail("[remote-strip-prefix]",
                 "gateway %s route %r forwards %s to the micro-frontend %s "
                 "(%s) with NO StripPrefix filter. These remotes are standalone nginx "
                 "images with <base href=\"/\"> and an SPA try_files fallback, so "
                 "%s/remoteEntry.json comes back as index.html with HTTP 200 and "
                 "Content-Type text/html; native federation JSON.parses that HTML "
                 "and the console renders BLANK. Add StripPrefix=%d (the segment "
                 "depth of this route's own path). If this container really does serve "
                 "the prefix itself, ship its nginx config in its manifest directory — "
                 "this check reads `location` blocks there and skips such routes by name."
                 % (gw, r.get("id"), path, key, why, path[:-3], depth))
            continue
        got = strips[0].split("=", 1)[1].strip()
        if got != str(depth):
            bad += 1
            fail("[remote-strip-prefix]",
                 "gateway %s route %r forwards %s to the micro-frontend %s "
                 "with %s, but the path has %d segment(s) before the wildcard. "
                 "Stripping too few leaves a prefix the container has no files "
                 "under (SPA fallback -> index.html with 200); stripping too many "
                 "eats a real path segment. It must be StripPrefix=%d."
                 % (gw, r.get("id"), path, key, strips[0], depth, depth))
    if not strip_checked:
        fail("[remote-strip-prefix]",
             "%d federation-remote bundle Service(s) were discovered (%s) but NOT ONE "
             "gateway route into the tier namespace(s) %s was left to strip-check — "
             "every candidate was skipped as apex-served or self-served. The pairing "
             "found nothing, so this check proved nothing."
             % (len(remotes), ", ".join(sorted(remotes)), ", ".join(sorted(tier_ns))))
    elif not bad:
        ok("[remote-strip-prefix]",
           "all %d gateway route(s) into the micro-frontend tier (%s) strip exactly "
           "their own path depth; %d bundle root(s) proven by descriptor/probe, the "
           "rest derived from the tier. NOT strip-checked, each for a derived reason "
           "and named here rather than skipped silently: %d apex-served [%s]; %d "
           "self-served prefix [%s]"
           % (len(strip_checked), ", ".join(sorted(tier_ns)), len(remotes),
              len(apex_served), "; ".join(apex_served) or "none",
              len(self_served), "; ".join(self_served) or "none"))


# ── 15b) …and that correctly-stripped route must point at the RIGHT remote ───
# DECLARED AS A SURVIVING MUTATION IN THE FIRST CUT, AND CLOSED HERE. StripPrefix=2
# on /social/matrix/** is exactly as correct when the route forwards to
# hugmesh-mastodon-ui as when it forwards to hugmesh-matrix-ui — [remote-strip-prefix]
# counts segments and never looks at the target's identity, and [federation-remote]
# only notices for the ONE Service a descriptor names. Swap two `uri:` lines in
# apps/20-gateway-fe.yaml and every gate stayed green while /social/matrix served the
# Mastodon shell.
#
# THE DERIVATION: a micro-frontend's mount path and its Service name are two spellings
# of the same feature slug, and the repo is consistent about it —
#   /social/matrix/**            -> hugmesh-matrix-ui
#   /admin/**                    -> hugmesh-admin-ui
#   /api-docs/**                 -> hugmesh-api-docs
#   /character-forge/**          -> hugmesh-character-forge-ui
#   /superadmin/service-catalog/** -> hugmesh-superadmin-service-catalog-ui
# so the LAST path segment before the wildcard must appear as a hyphen-delimited
# token run in the target Service name. Nothing is listed here: the pairs are read out
# of the route table each run.
#
# WHEN THIS IS WRONG: a remote whose mount path legitimately does not name its
# Service. That is a real possibility and the failure text says so — the fix is then
# to make the two agree (rename one) or, if they genuinely must differ, to give the
# remote a FederationModuleRegistration descriptor, which pins mountAt -> Service
# directly and is the stronger statement anyway.
def _slug_tokens(name):
    return [t for t in re.split(r"[^a-z0-9]+", name.lower()) if t]


def check_remote_route_targets(root):
    strip_checked, _apex, _self, remotes, tier_ns = _tier_routes(root)
    if not strip_checked:
        fail("[remote-route-target]",
             "no micro-frontend tier route was classified, so there is no route/target "
             "pair to check. See [remote-strip-prefix] for why discovery came up empty; "
             "this check must not report a pass on an empty set.")
        return
    declared = {}
    for _rel, doc in _federation_descriptors(root):
        spec = doc.get("spec") or {}
        m = REMOTE_ENTRY_RE.match(spec.get("remoteEntry") or "")
        if m and spec.get("mountAt"):
            declared[spec["mountAt"].rstrip("/")] = "%s.%s" % (m.group(1), m.group(2))
    bad = 0
    for gw, r, path, _depth, key, _wl_rel in strip_checked:
        if declared.get(path[:-3].rstrip("/")) == key:
            continue   # a descriptor pairs this mount with this Service outright
        svc = key.split(".", 1)[0]
        want = _slug_tokens(path[:-3].strip("/").split("/")[-1])
        have = _slug_tokens(svc)
        joined = "-".join(have)
        if "-".join(want) in joined:
            continue
        bad += 1
        fail("[remote-route-target]",
             "gateway %s route %r mounts %s but forwards it to Service %s, whose name "
             "does not contain the mount's own slug %r. A route pointed at the WRONG "
             "remote is invisible to every other check here: the StripPrefix count is "
             "still right, the Service still exists and is still healthy, and the user "
             "simply gets a different application than the URL promises. Either make the "
             "two agree, or give this remote a %s descriptor, which states mountAt -> "
             "Service outright and is checked by [federation-remote]."
             % (gw, r.get("id"), path, key, "-".join(want),
                FEDERATION_DESCRIPTOR_KIND))
    if not bad:
        ok("[remote-route-target]",
           "all %d micro-frontend tier route(s) forward to a Service whose name carries "
           "the mount path's own slug (%d tier namespace(s), %d descriptor/probe-proven "
           "bundle root(s))"
           % (len(strip_checked), len(tier_ns), len(remotes)))


# ── 16) a build-Job TEMPLATE's Secret mounts must be PROVISIONED AND SYNCED ──
# WHY (observed 2026-08-26). manifests/service-catalog-builder/kaniko-build-job.
# template.yaml mounts `service-catalog-builder-registry` as a `secret:` volume with
# NO `optional: true`, and nothing in the tree created it. Its README asserted the
# Secret was "ESO-materialized into the build namespace — never in git" as though an
# ExternalSecret existed. None did.
#
# WHAT THAT COSTS, precisely: a non-optional secret volume is a HARD kubelet
# precondition. The Job is created fine (the API server does not check that a
# referenced Secret exists), the Job controller reports a pod, and the pod sits in
# ContainerCreating/FailedMount until activeDeadlineSeconds — 1800s here. Not a 4xx
# the calling effector could surface, not a CrashLoopBackOff anybody watches: a
# thirty-minute silent hang. That is a worse failure than an outright error, and it
# is the one a template makes easy, because a template is never applied by ArgoCD
# and so is never validated by anything.
#
# DERIVED FROM THE TEMPLATE ITSELF. The Secret NAMES are read out of the template's
# volumes/imagePullSecrets, and the NAMESPACE out of the `kind: Namespace` its own
# directory ships (the same directory the Application syncs) — because the template
# writes it as the ${BUILD_NAMESPACE} placeholder and a literal here would just be a
# second copy of the value to drift. Rename the Secret in the template alone and
# this goes RED; that is the difference between a guard and a restatement.
#
# ── THREE HOLES A REVIEWER DROVE THROUGH THE FIRST CUT (2026-08-26) ──────────
# (i) `optional: true` WAS A SILENT ESCAPE HATCH. The first cut collected only
#     non-optional mounts, so adding one line to the kaniko volume dropped the mount
#     out of the checked set entirely — the pass line went from "all 2" to "all 1"
#     and nothing failed. It does not make the build work: kaniko then starts with no
#     /kaniko/.docker/config.json and the push 401s at the end of a full image build.
#     So OPTIONAL MOUNTS ARE CHECKED TOO, and counted separately on the pass line —
#     `optional:` changes WHEN the build dies, not WHETHER.
# (ii) A DIRECTORY THAT YIELDED NO REFS WAS SKIPPED IN SILENCE (`if not refs:
#     continue`). Deleting the whole volume block would have been a free pass. A
#     kaniko template is now held to a floor derived from its own args: a container
#     that runs `--destination=` PUSHES to a registry, and a push with no credential
#     Secret anywhere in its pod spec is reported, not skipped. Every directory that
#     yields nothing is printed by name with the reason.
# (iii) "THE FILE EXISTS" WAS TREATED AS "THE SECRET IS PROVISIONED". The provider
#     scan walked the filesystem and never consulted the kustomization graph, so
#     deleting the ONE line that wires the ExternalSecret into
#     external-secrets/kustomization.yaml left the gate green while ArgoCD would
#     never apply the file, the Secret would never materialise, and the pod would
#     hang for its full 1800s — the original defect, restored, undetected. This is
#     the same standard [federation-remote] step (c) already states out loud:
#     correct YAML that nothing syncs is indistinguishable from no YAML at all. A
#     provider now counts only if its own directory's kustomization lists it in
#     `resources:`, and an unwired file is reported AS unwired, by path, so the
#     failure names the one line to put back.
def _kustomization_resources(dirpath):
    """-> (has_kustomization, {resource entries}) for one directory."""
    kz = os.path.join(dirpath, "kustomization.yaml")
    if not os.path.exists(kz):
        kz = os.path.join(dirpath, "kustomization.yml")
        if not os.path.exists(kz):
            return False, set()
    try:
        doc = yaml.safe_load(open(kz, encoding="utf-8")) or {}
    except Exception:
        return True, set()
    out = set()
    for r in (doc.get("resources") or []):
        if isinstance(r, str):
            out.add(r.strip().lstrip("./"))
    return True, out


def _external_secret_targets(root):
    """-> (provided, unwired)

    provided : {"<secret>.<ns>"} that a SYNCED ExternalSecret/Secret manifest creates.
    unwired  : {"<secret>.<ns>": relpath} for a manifest that WOULD create it but is
               not listed in its own directory's kustomization `resources:`.

    The split is the whole point. A directory with a kustomization.yaml is rendered
    by that file and nothing else; a .yaml sitting beside it that no `resources:`
    entry names is dead text on disk. Counting it as a provider is how a one-line
    deletion re-opened defect 12 with the gate still green.
    """
    provided, unwired = set(), {}
    for dirpath, _dn, filenames in os.walk(root):
        has_kz, resources = _kustomization_resources(dirpath)
        defns = None
        kz = os.path.join(dirpath, "kustomization.yaml")
        if os.path.exists(kz):
            try:
                defns = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("namespace")
            except Exception:
                defns = None
        for name in sorted(filenames):
            if not name.endswith((".yaml", ".yml")):
                continue
            path = os.path.join(dirpath, name)
            wired = (not has_kz) or (name in resources)
            for d in docs_of(path):
                if d.get("kind") not in ("ExternalSecret", "Secret"):
                    continue
                meta = d.get("metadata") or {}
                ns = meta.get("namespace") or defns
                tgt = (((d.get("spec") or {}).get("target") or {}).get("name")
                       if d.get("kind") == "ExternalSecret" else None) or meta.get("name")
                key = "%s.%s" % (tgt, ns)
                if wired:
                    provided.add(key)
                else:
                    unwired.setdefault(key, os.path.relpath(path, root))
    return provided, unwired


def _template_secret_refs(doc):
    """-> {secret-name: optional?} for every Secret a pod spec mounts or pulls with.

    OPTIONAL MOUNTS ARE INCLUDED, flagged rather than dropped — see hole (i) above.
    """
    names = {}
    spec = ((doc.get("spec") or {}).get("template") or {}).get("spec") or {}
    for v in (spec.get("volumes") or []):
        sec = (v or {}).get("secret") or {}
        if sec.get("secretName"):
            names[sec["secretName"]] = bool(sec.get("optional"))
        for src in ((v or {}).get("projected") or {}).get("sources") or []:
            s2 = (src or {}).get("secret") or {}
            if s2.get("name"):
                names[s2["name"]] = bool(s2.get("optional"))
    for ips in (spec.get("imagePullSecrets") or []):
        if (ips or {}).get("name"):
            names.setdefault(ips["name"], False)
    return names


def _pushes_an_image(doc):
    """True if any container in this pod spec pushes to a registry (kaniko et al.).

    Read out of the container args, not from an image name: `--destination=` is the
    flag that makes a build a PUSH, and a push needs a credential.
    """
    spec = ((doc.get("spec") or {}).get("template") or {}).get("spec") or {}
    for c in (spec.get("containers") or []) + (spec.get("initContainers") or []):
        for a in ((c or {}).get("args") or []) + ((c or {}).get("command") or []):
            if "--destination" in str(a):
                return True
    return False


def check_build_template_secrets(root):
    provided, unwired = _external_secret_targets(root)
    template_dirs = defaultdict(list)
    for dirpath, _dn, filenames in os.walk(root):
        for name in sorted(filenames):
            if name.endswith(".template.yaml") or name.endswith(".template.yml"):
                template_dirs[dirpath].append(os.path.join(dirpath, name))
    if not template_dirs:
        fail("[build-template-secret]",
             "no *.template.yaml exists anywhere under specs/cluster. This check reads "
             "the Secret names out of those templates, so with none present it asserts "
             "nothing. If the naming convention changed, change it here too rather than "
             "letting the check pass empty.")
        return

    bad = checked = optional_checked = 0
    empty_dirs = []
    for dirpath in sorted(template_dirs):
        rel_dir = os.path.relpath(dirpath, root)
        # The build namespace this directory's Application creates. The templates say
        # ${BUILD_NAMESPACE}; the directory's own Namespace resource is what that
        # placeholder is bound to, and it is the namespace ESO must target.
        namespaces = set()
        for name in sorted(os.listdir(dirpath)):
            if not name.endswith((".yaml", ".yml")) or name.endswith(
                    (".template.yaml", ".template.yml")):
                continue
            for d in docs_of(os.path.join(dirpath, name)):
                if d.get("kind") == "Namespace":
                    namespaces.add((d.get("metadata") or {}).get("name"))
        refs = {}
        pushers = []
        for tpath in template_dirs[dirpath]:
            for d in docs_of(tpath):
                if d.get("kind") not in ("Job", "CronJob", "Deployment", "StatefulSet",
                                         "DaemonSet", "Pod"):
                    continue
                inner = d
                if d.get("kind") == "CronJob":
                    inner = ((d.get("spec") or {}).get("jobTemplate") or {})
                trel = os.path.relpath(tpath, root)
                if _pushes_an_image(inner):
                    pushers.append(trel)
                for n, is_opt in _template_secret_refs(inner).items():
                    if "$" in n or "{" in n:
                        continue           # placeholder, bound per build
                    refs[n] = (trel, is_opt)
        if not refs:
            # NO SILENT SKIP. A registry-pushing template with no credential Secret at
            # all is the same defect as one naming a Secret nobody creates — deleting
            # the volume must not be cheaper than renaming it.
            if pushers:
                bad += 1
                fail("[build-template-secret]",
                     "%s: %s runs a container with `--destination=` (it PUSHES an image) "
                     "but its pod spec mounts NO Secret and sets no imagePullSecrets. "
                     "Kaniko then starts with no /kaniko/.docker/config.json and the push "
                     "401s after a full image build. Deleting the credential volume must "
                     "not be a cheaper way past this gate than renaming it."
                     % (rel_dir, ", ".join(sorted(set(pushers)))))
            else:
                empty_dirs.append("%s (no Secret mount, no `--destination=` push)" % rel_dir)
            continue
        if len(namespaces) != 1:
            bad += 1
            fail("[build-template-secret]",
                 "%s: its template(s) mount Secret(s) %s, but the directory declares %d "
                 "`kind: Namespace` resource(s) (%s) — this check derives the build "
                 "namespace from that one Namespace and cannot say WHERE those Secrets "
                 "must exist. Do not hardcode the namespace here; fix the directory so "
                 "it declares exactly one."
                 % (rel_dir, sorted(refs), len(namespaces), sorted(namespaces) or "none"))
            continue
        ns = namespaces.pop()
        for secret_name in sorted(refs):
            trel, is_opt = refs[secret_name]
            checked += 1
            if is_opt:
                optional_checked += 1
            key = "%s.%s" % (secret_name, ns)
            if key in provided:
                continue
            bad += 1
            if key in unwired:
                fail("[build-template-secret]",
                     "%s mounts Secret %r in namespace %r, and %s WOULD provision it — "
                     "but that file is NOT listed in its own directory's kustomization "
                     "`resources:`, so kustomize never renders it and ArgoCD never "
                     "applies it. The Secret never materialises and the build pod hangs "
                     "in ContainerCreating until activeDeadlineSeconds, exactly as if "
                     "the file did not exist. Correct YAML that nothing syncs is "
                     "indistinguishable from no YAML at all — put the resources: line "
                     "back." % (trel, secret_name, ns, unwired[key]))
                continue
            fail("[build-template-secret]",
                 "%s mounts Secret %r in namespace %r%s, but NOTHING provisions it "
                 "there (no synced ExternalSecret target, no synced Secret manifest). "
                 "A non-optional secret volume is a hard kubelet precondition: the Job "
                 "is created, a pod appears, and it sits in ContainerCreating/"
                 "FailedMount until activeDeadlineSeconds — a silent hang, not an error "
                 "the caller can surface. Marking the mount `optional: true` does NOT "
                 "fix it; it only moves the failure from FailedMount to a 401 at push "
                 "time after a full image build. Because the Job is a TEMPLATE, ArgoCD "
                 "never applies it, so nothing else in this repo can see the missing "
                 "Secret."
                 % (trel, secret_name, ns,
                    " (mounted `optional: true`)" if is_opt else ""))
    if not checked:
        fail("[build-template-secret]",
             "found %d directory/directories with a *.template.yaml but extracted ZERO "
             "Secret mounts from them — the extraction has drifted from the templates' "
             "shape and this check proved nothing." % len(template_dirs))
    elif not bad:
        ok("[build-template-secret]",
           "all %d Secret mount(s) in build-Job templates are provisioned by a KUSTOMIZE-"
           "SYNCED manifest in the build namespace their own directory declares (%d of "
           "them mounted `optional: true` and checked anyway — optional changes when the "
           "build dies, not whether); %d template directory/directories yielded no "
           "mount and push nothing: %s"
           % (checked, optional_checked, len(empty_dirs),
              "; ".join(empty_dirs) or "none"))


# ── 17) every MCS category a workload claims must be LISTED in the identity matrix ─
# WHY (observed 2026-08-26). docs/SECURITY.md §3 had RESERVED `s0:c49` (with SA
# `sa-service-catalog-ui`) for the superadmin service-catalog console, whose
# Deployment did not exist yet. `edge-ai-analysis` later picked c49 with the comment
# "next free" — and it WAS next free by the only evidence available to that author: a
# scan of the live manifests, in which nothing carried c49. The [mcs] uniqueness check
# could not see the clash either, because it compares WORKLOADS and a reservation
# with no Deployment is not one. The collision surfaced only when the console's
# Deployment was finally written, months later, and by then the reservation had been
# quietly voided.
#
# The renumber was not the fix. The fix is that `edge-ai-analysis` had NO ROW IN THE
# MATRIX AT ALL — an unlisted workload cannot be avoided by the next person doing a
# "next free" scan, and the matrix is the only place a reservation can live. So: a
# level that appears in a workload manifest must also appear in docs/SECURITY.md §3,
# and no level may appear on two different rows of it (which is how a reservation and
# a live claim could coexist unnoticed).
#
# The doc is OUTSIDE the tree under test (the negative-control harness stages
# specs/cluster alone), so its location is resolved from HUGMESH_DOCS_DIR when set and
# from <root>/../../docs otherwise. If it cannot be read this check FAILS — it never
# skips: a gate that cannot look must not report a pass.
#
# EXEMPTIONS ARE SELF-VERIFYING, deliberately. This gate's own history is a FALSE
# exemption ("rendered by the service-catalog-builder ApplicationSet") that hid a
# missing Service for weeks, so an entry here is not taken on trust: the rationale
# names a file, and the level must actually be discussed in that file, or the
# exemption itself is reported as the failure.
MCS_DOC_EXEMPT = {
    # The casdoor-domain BASE overlay's placeholders. docs/DOMAIN-IDP.md states they
    # are "never meant to go live" — the per-domain ApplicationSet patches a real
    # per-domain level over them — so they are not identities the matrix should carry.
    "s0:c85": "docs/DOMAIN-IDP.md",
    "s0:c86": "docs/DOMAIN-IDP.md",
}


def _docs_dir(root):
    env = os.environ.get("HUGMESH_DOCS_DIR")
    if env:
        return env
    return os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(root))), "docs")


def check_mcs_documented(root):
    docs = _docs_dir(root)
    sec = os.path.join(docs, "SECURITY.md")
    if not os.path.exists(sec):
        fail("[mcs-documented]",
             "cannot read %s (docs dir %r) — the identity matrix is the authority this "
             "check compares against, so with it unreadable the check proves nothing and "
             "must not pass. Set HUGMESH_DOCS_DIR if the docs live elsewhere." % (sec, docs))
        return
    doc_text = open(sec, encoding="utf-8").read()
    rows = defaultdict(list)
    for line in doc_text.splitlines():
        if not line.startswith("|"):
            continue
        first = line.split("|")[1].strip() if line.count("|") > 1 else line
        for lv in re.findall(r"`(s0:c\d+)`", line):
            rows[lv].append(first)
    if not rows:
        fail("[mcs-documented]",
             "parsed ZERO `s0:cNN` cells out of %s's tables — the matrix format has "
             "drifted from what this check reads, so it would silently exempt every "
             "workload. Fix the parse, do not delete the check." % sec)
        return

    bad = 0
    for lv in sorted(rows, key=lambda x: int(x.split("c")[1])):
        if len(rows[lv]) > 1:
            bad += 1
            fail("[mcs-documented]",
                 "docs/SECURITY.md lists MCS category %s on %d different rows (%s). One "
                 "category, one identity — two rows is how a RESERVATION and a live claim "
                 "coexisted unnoticed until the reserved workload was finally deployed."
                 % (lv, len(rows[lv]), "; ".join(rows[lv])))

    claimed = defaultdict(set)
    for path in yaml_files(root):
        for d in docs_of(path):
            if d.get("kind") not in WORKLOAD_KINDS:
                continue
            for m in MCS_RE.finditer(dump_of(d)):
                claimed[m.group(1)].add((d.get("metadata") or {}).get("name"))
    for lv in sorted(claimed, key=lambda x: int(x.split("c")[1])):
        if lv in rows:
            continue
        evidence = MCS_DOC_EXEMPT.get(lv)
        if evidence is None:
            bad += 1
            fail("[mcs-documented]",
                 "workload(s) %s claim MCS category %s, which appears in NO row of "
                 "docs/SECURITY.md §3. The matrix is where the next 'next free' scan "
                 "looks and where a category can be RESERVED before its Deployment "
                 "exists; a claim that is not listed there is invisible to that scan — "
                 "which is exactly how s0:c49 was taken out from under a reservation. "
                 "Add the row." % (", ".join(sorted(claimed[lv])), lv))
            continue
        epath = os.path.join(docs, os.path.basename(evidence))
        if not os.path.exists(epath) or lv not in open(epath, encoding="utf-8").read():
            bad += 1
            fail("[mcs-documented]",
                 "MCS category %s (claimed by %s) is exempted from the matrix with the "
                 "rationale %r, but %s does not mention %s. An exemption whose stated "
                 "evidence does not exist is worse than no check: this gate already lost "
                 "weeks to one. Verify the rationale or drop the exemption."
                 % (lv, ", ".join(sorted(claimed[lv])), evidence, evidence, lv))
    if not bad:
        ok("[mcs-documented]",
           "all %d workload-claimed MCS categories appear in docs/SECURITY.md §3 (%d "
           "documented rows, %d self-verified exemption(s))"
           % (len(claimed), len(rows), len(MCS_DOC_EXEMPT)))



# ── 18) a CROSS-NAMESPACE gateway route needs a NetworkPolicy that admits it ──
# DECLARED AS A SURVIVING MUTATION IN THE FIRST CUT, AND CLOSED HERE. That cut said
# deriving "which gateway namespace must reach which UI pod" would need the gateway
# pods' real labels, "which only exist on a cluster". That was wrong twice over: the
# route table names the gateway AND its target, apps/*-gateway-*.yaml names each
# gateway's own destination namespace, and NAMESPACE-level admittance is all a
# NetworkPolicy from-set needs to be judged on. Nothing here needs a cluster.
#
# WHAT IT COSTS WHEN IT IS MISSING. manifests/networkpolicy/tier-ingress.yaml's
# hugmesh-frontend policy is `podSelector: {}` — it selects EVERY frontend pod, which
# makes every frontend pod default-deny for ingress — and its from-set is exactly
# hugmesh-frontend (self), devops and ingress-nginx. The superadmin Service Catalog
# console is the first frontend workload whose only front door is a gateway in
# ANOTHER namespace (hugmesh-superadmin-gateway, in hugmesh-pki), so without
# manifests/networkpolicy/superadmin-ui-ingress.yaml the pod runs Ready, `kubectl get`
# is clean, the Deployment is healthy — and every request through its gateway dies in
# the CNI with no event, no restart and no pod-side log. Deleting that one file used
# to be free.
#
# THE RULE, and it is deliberately narrow: for each in-cluster gateway route whose
# TARGET namespace differs from the GATEWAY's own namespace, if any Ingress
# NetworkPolicy in the target namespace selects the target pod (which makes it
# default-deny), then at least one of the policies selecting it must admit the
# gateway's namespace on the target port. Where NO policy selects the pod there is no
# default-deny and nothing to prove — that case is COUNTED AND NAMED on the pass
# line, never skipped in silence.
#
# Everything is read out of the tree: the gateway namespace from
# spec.destination.namespace, the target pod's labels from the Service selector and
# the backing workload, the peer namespace from
# `namespaceSelector.matchLabels[kubernetes.io/metadata.name]` (the convention
# db-ingress.yaml and tier-ingress.yaml already use throughout).
def _gateway_namespaces(root):
    """-> {gateway-instance-name: the namespace its Application deploys into}."""
    out = {}
    appdir = os.path.join(root, "apps")
    if not os.path.isdir(appdir):
        return out
    for name in sorted(os.listdir(appdir)):
        if "gateway" not in name or not name.endswith(".yaml"):
            continue
        for d in docs_of(os.path.join(appdir, name)):
            if d.get("kind") != "Application":
                continue
            spec = d.get("spec") or {}
            values = ((spec.get("source") or {}).get("helm") or {}).get("values")
            if not isinstance(values, str):
                continue
            try:
                v = yaml.safe_load(values)
            except Exception:
                continue
            inst = ((v or {}).get("instance") or {}).get("name")
            ns = (spec.get("destination") or {}).get("namespace")
            if inst and ns:
                out[inst] = ns
    return out


def _selector_matches(sel, labels):
    """k8s LabelSelector semantics. `{}`/None selects EVERYTHING (k8s, not Python)."""
    if not sel:
        return True
    for k, v in (sel.get("matchLabels") or {}).items():
        if labels.get(k) != v:
            return False
    for expr in (sel.get("matchExpressions") or []):
        key, op = (expr or {}).get("key"), (expr or {}).get("operator")
        vals = (expr or {}).get("values") or []
        cur = labels.get(key)
        if op == "In" and cur not in vals:
            return False
        if op == "NotIn" and cur in vals:
            return False
        if op == "Exists" and key not in labels:
            return False
        if op == "DoesNotExist" and key in labels:
            return False
    return True


def _netpols(root):
    """-> [(relpath, ns, doc)] for every NetworkPolicy a kustomization actually renders.

    WIRED-ONLY, for the same reason [build-template-secret] counts only synced
    providers: a policy file that its own directory's kustomization does not list in
    `resources:` is never applied, so counting it as protection would let one deleted
    line re-open a route that dies in the CNI while the gate stayed green.
    """
    out = []
    # bootstrap/kind-local is the KIND lane's own scaffolding, applied by
    # bootstrap-kind.sh and never by Argo (kind-edge-netpol.yaml says so). Since
    # #1540 its edge policies admit every pod in the cluster, so counting them would
    # make every production route look protected and hide a deleted per-pod policy.
    kind_local = os.path.join(root, "bootstrap", "kind-local")
    for dirpath, _dn, filenames in os.walk(root):
        if dirpath == kind_local or dirpath.startswith(kind_local + os.sep):
            continue
        has_kz, resources = _kustomization_resources(dirpath)
        defns = None
        kz = os.path.join(dirpath, "kustomization.yaml")
        if os.path.exists(kz):
            try:
                defns = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("namespace")
            except Exception:
                defns = None
        for name in sorted(filenames):
            if not name.endswith((".yaml", ".yml")):
                continue
            if has_kz and name not in resources:
                continue
            path = os.path.join(dirpath, name)
            for d in docs_of(path):
                if d.get("kind") != "NetworkPolicy":
                    continue
                meta = d.get("metadata") or {}
                out.append((os.path.relpath(path, root),
                            meta.get("namespace") or defns, d))
    return out


def _target_pod_port(svc_doc, route_port, wl_doc):
    """Resolve the Service port a route names down to the POD port a policy gates."""
    ports = (svc_doc.get("spec") or {}).get("ports") or []
    chosen = None
    for p in ports:
        if (p or {}).get("port") == route_port:
            chosen = p
            break
    if chosen is None and ports:
        chosen = ports[0]
    if chosen is None:
        return route_port
    tgt = chosen.get("targetPort", chosen.get("port"))
    if isinstance(tgt, int):
        return tgt
    spec = ((wl_doc.get("spec") or {}).get("template") or {}).get("spec") or {} \
        if wl_doc else {}
    for c in (spec.get("containers") or []):
        for cp in ((c or {}).get("ports") or []):
            if (cp or {}).get("name") == tgt:
                return cp.get("containerPort")
    return chosen.get("port")


def check_gateway_netpol(root):
    gw_ns = _gateway_namespaces(root)
    if not gw_ns:
        fail("[gateway-netpol]",
             "could not resolve ANY gateway's own namespace from apps/*gateway*.yaml "
             "(spec.destination.namespace). Every assertion below is derived from that "
             "map, so with it empty this check proves nothing and must not pass.")
        return
    services = _service_index(root)
    workloads = _workload_index(root)
    policies = _netpols(root)

    checked = bad = 0
    unrestricted = []
    for gw, routes in sorted(_gateways(root).items()):
        src_ns = gw_ns.get(gw)
        if not src_ns:
            continue
        for r in routes:
            if not isinstance(r, dict):
                continue
            m = URI_RE.match(r.get("uri") or "")
            if not m:
                continue
            svc, dst_ns = m.group(1), m.group(2)
            if dst_ns == src_ns:
                continue                      # same namespace: not this check's claim
            key = "%s.%s" % (svc, dst_ns)
            if key not in services:
                continue                      # [route-service] owns that failure
            svc_doc = services[key][1]
            sel = (svc_doc.get("spec") or {}).get("selector") or {}
            back = _backing_workload(root, key, services, workloads)
            if not back or not sel:
                continue                      # [federation-remote]/[route-service] own it
            wl_rel, wl_doc = back
            labels = (((wl_doc.get("spec") or {}).get("template") or {})
                      .get("metadata") or {}).get("labels") or {}
            port_txt = (r.get("uri") or "").rsplit(":", 1)[-1].rstrip("/")
            route_port = int(port_txt) if port_txt.isdigit() else 80
            pod_port = _target_pod_port(svc_doc, route_port, wl_doc)

            selecting = [(prel, p) for (prel, pns, p) in policies
                         if pns == dst_ns
                         and "Ingress" in ((p.get("spec") or {}).get("policyTypes")
                                           or ["Ingress"])
                         and _selector_matches((p.get("spec") or {}).get("podSelector"),
                                               labels)]
            if not selecting:
                unrestricted.append("%s -> %s (no Ingress policy selects that pod)"
                                    % (gw, key))
                continue
            checked += 1
            admitted = False
            for _prel, p in selecting:
                for rule in ((p.get("spec") or {}).get("ingress") or []):
                    froms = (rule or {}).get("from")
                    peer_ok = False
                    if not froms:
                        peer_ok = True         # `from` absent/empty == every source
                    for peer in (froms or []):
                        nsel = (peer or {}).get("namespaceSelector")
                        if nsel is None:
                            continue           # podSelector-only == same namespace only
                        want = (nsel.get("matchLabels") or {}).get(
                            "kubernetes.io/metadata.name")
                        if want is None or want == src_ns:
                            peer_ok = True
                            break
                    if not peer_ok:
                        continue
                    rports = (rule or {}).get("ports")
                    if not rports or any((rp or {}).get("port") in (pod_port, None)
                                         for rp in rports):
                        admitted = True
                        break
                if admitted:
                    break
            if admitted:
                continue
            bad += 1
            fail("[gateway-netpol]",
                 "gateway %s (namespace %r) route %r forwards to %s on pod port %s, but "
                 "NO NetworkPolicy in %r admits %r to that pod — %d policy/policies do "
                 "select it (%s), which makes it default-deny for Ingress. The pod runs "
                 "Ready, the Deployment is healthy and `kubectl get` is clean while "
                 "every request through this gateway dies in the CNI: no event, no "
                 "restart, no pod-side log, just a gateway timeout. Add a per-pod "
                 "ingress policy admitting %r on %s (see manifests/networkpolicy/"
                 "superadmin-ui-ingress.yaml) rather than widening the tier from-set, "
                 "which would admit every pod in %r to every pod in %r."
                 % (gw, src_ns, r.get("id"), key, pod_port, dst_ns, src_ns,
                    len(selecting), ", ".join(sorted(pr for pr, _ in selecting)),
                    src_ns, pod_port, src_ns, dst_ns))
    if not checked:
        fail("[gateway-netpol]",
             "not ONE cross-namespace gateway route landed on a pod that any Ingress "
             "NetworkPolicy selects, so this check asserted nothing. Either the route "
             "table or the policy set has drifted out from under it; a gate that "
             "matches nothing must not report a pass.")
    elif not bad:
        ok("[gateway-netpol]",
           "all %d cross-namespace gateway route(s) onto a default-denied pod are "
           "admitted by a NetworkPolicy naming the gateway's own namespace on the "
           "route's pod port; %d further cross-namespace route(s) land on pods NO "
           "Ingress policy selects (no default-deny, nothing to admit): %s"
           % (checked, len(unrestricted), "; ".join(sorted(unrestricted)) or "none"))


# ── 19) the ServiceAccount half of the identity matrix ───────────────────────
# DECLARED AS A SURVIVING MUTATION IN THE FIRST CUT, AND CLOSED HERE. [mcs-documented]
# pins the SELinux column of docs/SECURITY.md §3; the ServiceAccount column was still
# prose, so changing this console's `serviceAccountName` off the RESERVED
# `sa-service-catalog-ui` — or deleting the line, or deleting the ServiceAccount
# manifest — cost nothing. The SA is the workload's cluster identity: its RBAC, its
# projected token audience and the subject every Role/RoleBinding in the tree names.
#
# TWO ASSERTIONS, both derived:
#   (a) NO DANGLING BINDINGS. Every `serviceAccountName` a workload sets must resolve
#       to a ServiceAccount authored in the SAME namespace. A workload naming an SA
#       that does not exist never starts (the pod is rejected outright). Measured over
#       this tree: 0 violations today, so this is a floor, not a wish.
#   (b) THE MATRIX IS BINDING WHERE BOTH HALVES EXIST. Where docs/SECURITY.md §3 pins
#       one `sa-*` name against an MCS level, and a ServiceAccount by that name really
#       is authored in the workload's namespace, the workload claiming that level MUST
#       bind it. Both halves must exist for the row to be enforceable — which is why
#       rows whose SA is `per-app SA` / `(per-build)` / `—`, and rows naming an SA no
#       manifest creates, are COUNTED AND NAMED on the pass line instead of being
#       dropped. There are 14 of the latter in this tree: a real, pre-existing gap
#       (the documented `sa-admin-bff`, `sa-federation`, `sa-mod-bff`… do not exist as
#       objects at all), out of this unit's scope to fix, and stated rather than
#       hidden so the next reader sees the number instead of a clean green line.
SA_CELL_RE = re.compile(r"^`(sa-[a-z0-9][a-z0-9-]*)`$")


def check_workload_service_accounts(root):
    docs = _docs_dir(root)
    sec = os.path.join(docs, "SECURITY.md")
    if not os.path.exists(sec):
        fail("[workload-sa]",
             "cannot read %s (docs dir %r) — the §3 identity matrix is the authority "
             "for the ServiceAccount column, so with it unreadable this check proves "
             "nothing. Set HUGMESH_DOCS_DIR if the docs live elsewhere." % (sec, docs))
        return

    accounts = set()
    for path in yaml_files(root):
        for d in docs_of(path):
            if d.get("kind") == "ServiceAccount":
                meta = d.get("metadata") or {}
                accounts.add((meta.get("name"), meta.get("namespace")))
    if not accounts:
        fail("[workload-sa]",
             "found ZERO `kind: ServiceAccount` manifests under specs/cluster. Both "
             "assertions below resolve against that set, so with it empty every binding "
             "would look dangling and every matrix row unenforceable — the extraction "
             "has drifted, fix it rather than letting the check pass.")
        return

    bad = 0
    bound = 0
    for wl_rel, wl_ns, wl in _workload_index(root):
        spec = ((wl.get("spec") or {}).get("template") or {}).get("spec") or {}
        sa = spec.get("serviceAccountName")
        if not sa or sa == "default":
            continue
        bound += 1
        if (sa, wl_ns) in accounts:
            continue
        bad += 1
        fail("[workload-sa]",
             "%s binds serviceAccountName %r, but NO ServiceAccount by that name is "
             "authored in namespace %r anywhere under specs/cluster. The kubelet cannot "
             "admit a pod whose ServiceAccount does not exist, so this workload never "
             "starts at all — and unlike a bad image it fails before any container log "
             "exists to explain it." % (wl_rel, sa, wl_ns))

    rows = defaultdict(list)
    for line in open(sec, encoding="utf-8").read().splitlines():
        if not line.startswith("|"):
            continue
        cells = [c.strip() for c in line.strip("|").split("|")]
        if len(cells) < 2:
            continue
        for lv in re.findall(r"`(s0:c\d+)`", line):
            rows[lv].append((cells[0], cells[1]))

    claimed = defaultdict(list)
    for wl_rel, wl_ns, wl in _workload_index(root):
        for m in MCS_RE.finditer(dump_of(wl)):
            claimed[m.group(1)].append((wl_rel, wl_ns, wl))

    unenforceable = []

    # (b2) THE DOCS SIDE OF THE SAME BINDING. Checked FIRST, and separately, because
    # the (b) loop below can only enforce a row whose named SA really exists — so
    # RENAMING THE CELL would otherwise un-enforce the row in silence, which is the
    # same "edit the authority instead of the artefact" move [mcs-documented]'s
    # self-verifying exemptions exist to stop. Read the other way round: a workload
    # that binds a reserved-shape `sa-*` ServiceAccount which EXISTS must be named by
    # its own MCS row. Rows whose SA cell is `per-app SA` / `(per-build)` / `—` are
    # counted as unenforceable rather than failed — that is a documentation posture,
    # not a contradiction.
    sa_bound = 0
    for wl_rel, wl_ns, wl in _workload_index(root):
        got = (((wl.get("spec") or {}).get("template") or {})
               .get("spec") or {}).get("serviceAccountName")
        if not got or not got.startswith("sa-") or (got, wl_ns) not in accounts:
            continue
        for m in MCS_RE.finditer(dump_of(wl)):
            row = rows.get(m.group(1))
            if not row or len(row) != 1:
                continue
            doc_name, sa_cell = row[0]
            cell = SA_CELL_RE.match(sa_cell)
            if not cell:
                unenforceable.append("%s (%s) binds %s but its matrix row states %r, "
                                     "not one reserved name"
                                     % (m.group(1), doc_name, got, sa_cell))
                continue
            sa_bound += 1
            if cell.group(1) == got:
                continue
            bad += 1
            fail("[workload-sa]",
                 "%s binds ServiceAccount %r and claims MCS category %s, but that "
                 "category's docs/SECURITY.md §3 row (%s) reserves %r instead. The "
                 "matrix is the authority the next 'which identity is free' scan reads, "
                 "so the two must not disagree — and editing the ROW rather than the "
                 "manifest is exactly how a reservation gets quietly voided. Fix "
                 "whichever half is wrong; do not leave both."
                 % (wl_rel, got, m.group(1), doc_name, cell.group(1)))

    enforced = 0
    for lv in sorted(claimed, key=lambda x: int(x.split("c")[1])):
        row = rows.get(lv)
        if not row or len(row) != 1:
            continue                       # [mcs-documented] owns the missing/dup row
        doc_name, sa_cell = row[0]
        m = SA_CELL_RE.match(sa_cell)
        if not m:
            continue                       # `per-app SA` / `(per-build)` / `—`
        want = m.group(1)
        for wl_rel, wl_ns, wl in claimed[lv]:
            if (want, wl_ns) not in accounts:
                unenforceable.append("%s pins %s for %s but no such ServiceAccount is "
                                     "authored in %s" % (lv, want, doc_name, wl_ns))
                continue
            enforced += 1
            got = (((wl.get("spec") or {}).get("template") or {})
                   .get("spec") or {}).get("serviceAccountName")
            if got == want:
                continue
            bad += 1
            fail("[workload-sa]",
                 "%s claims MCS category %s, whose docs/SECURITY.md §3 row RESERVES "
                 "ServiceAccount %r — and that ServiceAccount is authored in %r — but "
                 "the workload binds %r. The SA is the pod's cluster identity: its "
                 "RBAC, its projected-token audience and the subject every RoleBinding "
                 "names. Drifting off the reserved name leaves the reserved SA an "
                 "unused object and the pod running as something the matrix does not "
                 "describe, with neither half complaining."
                 % (wl_rel, lv, want, wl_ns, got))

    if not enforced or not sa_bound:
        fail("[workload-sa]",
             "not ONE workload-claimed MCS category resolved to a docs/SECURITY.md §3 "
             "row naming an `sa-*` ServiceAccount that also exists in the tree, so "
             "assertion (b) checked nothing. The matrix format or the SA naming "
             "convention has drifted; fix the parse rather than leaving a vacuous pass.")
    elif not bad:
        ok("[workload-sa]",
           "all %d workload ServiceAccount binding(s) resolve to a ServiceAccount "
           "authored in the same namespace; all %d whose docs/SECURITY.md §3 row "
           "reserves a concrete `sa-*` name bind exactly that name, and all %d that "
           "bind a reserved-shape `sa-*` are named by their own matrix row (both "
           "directions, so neither the manifest nor the doc can drift alone); %d "
           "further matrix row(s) are NOT enforceable (stated, not skipped): %s"
           % (bound, enforced, sa_bound, len(unenforceable),
              "; ".join(sorted(set(unenforceable))) or "none"))


# ── 13) image pins: no :latest, no untagged, no floating channel tag; THIRD-PARTY by digest ──
# WHY. specs/cluster/manifests/owncast/kustomization.yaml shipped
# `newTag: latest` for the upstream owncast/owncast image. Rendered with
# `kubectl kustomize` that is `image: owncast/owncast:latest`: every pod restart (or
# a node that has not cached it) pulls whatever the publisher pushed last, so the
# running service is neither reproducible nor reviewable, and a compromised or
# careless upstream push reaches the cluster with no commit in this repo. The
# tube-media sidecar's nginx was the same shape one step milder (`1.27-alpine`: a
# mutable minor tag, no digest). This gate read none of it.
#
# The first version of this check read only a Kustomization's `images:` list and a
# workload's literal `image:`, and only refused `latest` and untagged refs on the
# workload side. A review got a mutable image past it three ways, each rendering a
# floating tag with the gate green: a raw `image: owncast/owncast:stable`; a
# `kind: Component` carrying `newTag: latest`; and a JSON6902 patch replacing
# /spec/template/spec/containers/0/image with `owncast/owncast:develop`. The root
# cause is that an image ref can be SET in many places and the check read two of
# them. So each place listed below is read, the listed places that cannot be read
# statically fail CLOSED, and the same rule (one function, _judge_ref) is applied
# to every ref found there:
#
#   WHERE an image is set, and how each is read:
#     - `images:` entries of every kustomize doc of kind Kustomization OR Component;
#     - every `image:` key anywhere in a non-kustomization manifest (containers,
#       initContainers, helm values `image: {registry, repository, tag, digest}`),
#       including YAML or JSON embedded in ANY string, single-line included (a
#       ConfigMap's helper-pod template, an Argo `helm.values: |` block), with
#       every value of a duplicated key kept, plus a text backstop over each string
#       for `image: x` / `"image":"x"` / `--image=x` the parsers cannot read. A ref
#       found inside a string gets no `images:` rewrite exemption (kustomize does
#       not rewrite text);
#     - `configMapGenerator:` / `secretGenerator:` `literals`, `files` and `envs`
#       values, read the same way (a missing file fails closed);
#     - an Argo helm source's `parameters:`, merged onto its values the way helm
#       --set applies them; `valueFiles:` / `fileParameters:` (values outside this
#       tree) fail closed, and a helm `image:` map that sets a tag or digest with no
#       repository (an override of a chart default this tree cannot name) fails
#       closed;
#     - `patches:` / `patchesStrategicMerge:` / `patchesJson6902:` of a Kustomization or
#       Component, inline or by file: a JSON6902 op whose path ends in `/image` is
#       judged by its value, an op that adds a whole container is walked, and a
#       `copy`/`move` onto an image path (value taken from elsewhere) fails closed;
#     - an Argo Application's `kustomize.images` overrides and `kustomize.patches`;
#     - fail CLOSED (refused outright, the check cannot see the result): a
#       `replacements:` target whose fieldPath names an image, a kustomization using
#       `transformers:` / `generators:` / `helmCharts:`, an image ref containing a
#       `$(VAR)` substitution, and a patch file that is missing or does not parse.
#   THE RULE (_judge_ref, on the ref the cluster would pull):
#     a) never `latest` (any case), never untagged and undigested (an implicit
#        :latest), and a digest must be `sha256:` + 64 lowercase hex;
#     b) a THIRD-PARTY ref (any host but registry.hugmesh.net; a bare `hugmesh/x`
#        counts, since unrewritten it pulls from Docker Hub) without a digest must carry a version-shaped tag with no
#        channel word in it: `stable`, `edge`, `develop`, `mainline`, `_edge`,
#        `nightly`, ... are refused;
#     c) a THIRD-PARTY ref without a digest is refused unless its exact name:tag is
#        listed in RAW_DIGEST_KNOWN_GAPS (a ratchet: a new image, or a changed tag on
#        an old one, must carry a digest);
#     d) a kustomize `images:` entry keeps its stricter rules: a non-string newTag
#        is refused (YAML reads 1.30 as 1.3), a repeated-character placeholder digest
#        is refused, and a third-party entry needs a version tag AND a digest unless
#        listed in IMAGE_DIGEST_KNOWN_GAPS by its full directory, name AND exact tag.
#   A raw or patched ref is exempt from (a)-(c) only when an `images:` entry of the
#   kustomization in its own directory (or a Component that kustomization includes)
#   rewrites that exact name, and no kustomization in another directory includes the
#   same file without rewriting it; that entry is then judged by (d) instead. A
#   literal `:latest` gets no exemption.
#
#   RENDER CROSS-CHECK. When kubectl is on PATH (and HUGMESH_IMAGE_PIN_RENDER is not
#   0), every Kustomization directory is rendered with `kubectl kustomize` and every
#   image in the output is judged by the same _judge_ref, with no exemptions: that is
#   the form the cluster receives, so a spelling the static reader missed still
#   fails. A directory that does not render fails. Without kubectl (the python:3-slim
#   CI image) the cross-check does not run and the PASS line says so.
#
#   ALSO REFUSED: an extensionless `Kustomization` file and a remote (URL / git)
#   resources/components/bases entry, neither of which the static reader can read.
#
#   ROUND 4 (every file the cluster applies, every spelling a consumer reads):
#     - .json manifests are read (an Argo directory source applies .yaml, .yml and
#       .json, any case); a .jsonnet/.libsonnet file, a symlink, JSON that does not
#       parse, and an Argo source in this repo whose path leaves specs/cluster
#       (ApplicationSet list elements substituted; any other templated path) fail
#       closed; a kustomize `resources:` file of any other name is read as YAML;
#     - every file of an in-tree chart (templates, helpers, embeddable files) is read
#       by text: a template image line built only from `.Values.*.image.*` is judged
#       through the values, any other template expression on an image is refused;
#       with helm on PATH (and render on) each chart is also rendered with its own
#       values and with each Argo app's values/valuesObject/parameters, and judged;
#     - a ConfigMap's `binaryData` and a Secret's `data` are base64-decoded and read
#       like any embedded string; a YAML `!!binary` value is decoded; base64 or bytes
#       that are not UTF-8 text fail closed; an `image:` of any other type fails;
#     - the text backstop reads `--image x` (space, tab, quotes, a backslash-newline
#       continuation), `kubectl set image <res> c=x`, a YAML tag/anchor or block
#       scalar before the value, and a value on the next line; a value that is a
#       `$VAR` or a `{{ }}` template is refused, not skipped;
#     - a ref is skipped as a placeholder only when no kubelet could pull it (an
#       uppercase letter in the repository path), not because it contains a word;
#     - catalog/ is the only place a top-level string `image:` without apiVersion is
#       read as a descriptor (a chart's values.yaml has no apiVersion either).
#
# NOT CLOSED, stated rather than skipped: FIRST-PARTY images are tracked by the
# moving `main` tag (the image-builder pushes an immutable short-SHA / release tag
# next to it from the same build; the kustomizations follow the moving one). This
# check refuses `latest` and untagged first-party refs and NOTHING else on them:
# pinning them needs a release step that writes the immutable tag or digest back,
# which does not exist yet. A version tag on a RAW_DIGEST_KNOWN_GAPS image
# (`postgres:16-alpine`, `hashicorp/vault:1.18`) still moves on upstream patch
# releases. Images a third-party helm chart defaults internally are not visible
# here; only the values this tree sets are. Third-party images that predate rule (d)
# are listed in IMAGE_DIGEST_KNOWN_GAPS below with their real reason. Every list
# below is a ratchet, not an approval: an entry that no longer matches anything, or
# has since gained a digest, fails as stale so a list cannot outlive its gap.
IMAGE_DIGEST_KNOWN_GAPS = {
    # "<kustomization dir, relative to specs/cluster>:<effective image name>:<exact tag>":
    # reason. The key carries the FULL relative directory (not its basename, which any
    # other directory of the same name would share) and the EXACT tag: retagging an
    # entry (4.6.2 -> 4, a floating major) is a new ref and must carry a digest.
    "manifests/coturn:coturn/coturn:4.6.2":
        "pinned by version tag, digest not yet recorded",
    "manifests/nvidia-device-plugin:nvcr.io/nvidia/k8s-device-plugin:v0.15.0":
        "pinned by version tag, digest not yet recorded",
    "manifests/edge-ai:ollama/ollama:0.40.0":
        "pinned by version tag; tests/scripts/test-edge-ai-ollama-pin.sh compares "
        "the tag in two files and has not been taught about a digest yet",
    "manifests/anubis:ghcr.io/techarohq/anubis:v1.25.0":
        "pinned by version tag; tests/scripts/test-anubis-env-gate.sh reads the "
        "tag and has not been taught about a digest yet",
}

# Third-party refs written outside a kustomize `images:` entry (a workload, a helm
# values block, an embedded pod template) by a version tag and no digest, as shipped
# when this ratchet was introduced. Exact `name:tag`; a different tag on the same
# image is a NEW ref and must carry a digest.
RAW_DIGEST_KNOWN_GAPS = {
    "alpine:3.20",
    "bitnamilegacy/kafka:3.7.1-debian-12-r9",
    "bitnamilegacy/kubectl:1.28.5",
    "busybox:1.37",
    "casbin/casdoor:3.80.0",
    "clickhouse/clickhouse-server:25.3-alpine",
    "cloudflare/cloudflared:2024.10.0",
    "codeberg.org/forgejo/forgejo:9.0.3",
    "docker.io/bitnamilegacy/cassandra:5.0.5",
    # apps/00-cassandra.yaml: the cassandra chart 12.3.11 default tag, written out in
    # round 5 when a repository-only helm image map stopped being read as "no ref".
    "docker.io/bitnamilegacy/cassandra:5.0.5-debian-12-r7",
    "docker.io/bitnamilegacy/kubectl:1.30",
    "docker.io/bitnamilegacy/kubectl:1.31",
    "gcr.io/kaniko-project/executor:v1.23.2",
    "ghcr.io/matrix-construct/tuwunel:v1.7.0",
    "hashicorp/vault:1.18",
    "hashicorp/vault:1.21.4",
    "nginxinc/nginx-unprivileged:1.27-alpine",
    "otel/opentelemetry-collector-contrib:0.153.0",
    "postgres:16-alpine",
    "python:3.12-alpine",
    "rancher/local-path-provisioner:v0.0.30",
    "registry.k8s.io/coredns/coredns:v1.11.3",
    "registry.k8s.io/kubectl:v1.31.3",
    "uptrace/uptrace:2.0.3",
    "velero/velero-plugin-for-aws:v1.14.1",
    "velero/velero:v1.18.1",
}

# Third-party refs whose tag is a floating channel name and which could not be pinned
# when this ratchet was introduced. Exact `name:tag` -> reason.
# (Empty since hugmesh-akkoma replaced git.akkoma.dev/akkomagang/akkoma:stable, whose
# host does not resolve and which upstream never published: images/akkoma/.)
FLOATING_TAG_KNOWN_GAPS = {
}

_DIGEST_RE = re.compile(r"^sha256:[0-9a-f]{64}$")
_VERSION_TAG_RE = re.compile(r"^v?[0-9][A-Za-z0-9._+-]*$")
# A channel word anywhere in the tag, delimited by a non-alphanumeric or the tag's
# ends: `6.6-24.04_edge`, `1.2-stable`, `3-develop`. `rc1` / `alpine` do not match.
_FLOATING_WORD_RE = re.compile(
    r"(?:^|[^a-z0-9])(latest|stable|edge|beta|alpha|candidate|nightly|dev|devel|develop|"
    r"main|master|mainline|rolling|testing|unstable|current|next|canary|snapshot|head|"
    r"trunk|preview|experimental|lts)(?:[^a-z0-9]|$)", re.I)
_FIRST_PARTY_HOST = "registry.hugmesh.net"
_KUSTOMIZE_KINDS = ("Kustomization", "Component")
_UNREADABLE_KUSTOMIZE_KEYS = ("transformers", "generators", "helmCharts", "helmGlobals")


def _split_image_ref(ref):
    """'host:5000/org/name:tag@sha256:..' -> (name, tag, digest); tag/digest may be ''."""
    digest = ""
    if "@" in ref:
        ref, digest = ref.split("@", 1)
    tag = ""
    last = ref.rsplit("/", 1)[-1]
    if ":" in last:
        ref, tag = ref.rsplit(":", 1)
    return ref, tag, digest


def _is_first_party(name):
    """Only the platform's own registry host. A BARE `hugmesh/x` that nothing rewrites
    pulls from Docker Hub's `hugmesh` namespace, which this repo does not control, so
    it is judged as third-party (a rewritten one is governed by its `images:` entry)."""
    parts = name.split("/")
    return len(parts) > 1 and parts[0] == _FIRST_PARTY_HOST


def _floating_tag(tag):
    return not _VERSION_TAG_RE.match(tag) or bool(_FLOATING_WORD_RE.search(tag))


def _is_placeholder_ref(ref):
    """A ref no kubelet can pull at all (InvalidImageName), so it cannot be a mutable
    pin: an uppercase letter in a repository path component (the reference grammar
    allows uppercase only in the registry host), e.g. REPLACE_WITH_CUSTOM_AKKOMA_IMAGE.
    Not a substring test: `curl:REPLACE_WITH_ANY` is a valid (mutable) tag and is
    judged, and a `{{ }}` template expression is refused by _judge_ref, not skipped."""
    name = _split_image_ref(ref.strip())[0]
    if "$" in name or "{" in name:
        return False
    parts = name.split("/")
    if len(parts) > 1 and ("." in parts[0] or ":" in parts[0] or parts[0] == "localhost"):
        parts = parts[1:]
    return any(c.isupper() for p in parts for c in p)


def _judge_ref(ref, used):
    """None if `ref` may be pulled as written, else the reason it may not.

    `used` collects the RAW_DIGEST/FLOATING_TAG gap keys this ref relied on, so an
    entry nothing relies on any more can be reported stale."""
    ref = ref.strip()
    if "$" in ref:
        return "contains a variable substitution, so the pulled ref cannot be read here"
    if "{{" in ref or "}}" in ref:
        return ("contains a template expression (an ApplicationSet / helm `{{ }}`), so the "
                "pulled ref cannot be read here: write the image literally")
    name, tag, digest = _split_image_ref(ref)
    if tag.lower() == "latest":
        return "uses the mutable :latest tag"
    if digest:
        if not _DIGEST_RE.match(digest):
            return "has digest %r, which is not sha256:<64 lowercase hex>" % digest
        return None
    if not tag:
        return "has no tag and no digest (an implicit :latest)"
    if _is_first_party(name):
        return None
    key = "%s:%s" % (name, tag)
    if key in FLOATING_TAG_KNOWN_GAPS:
        used.add(key)
        return None
    if _floating_tag(tag):
        return ("is third-party with tag %r, a floating channel name or not a version: "
                "stable/edge/develop/mainline-style tags move under the cluster" % tag)
    if key in RAW_DIGEST_KNOWN_GAPS:
        used.add(key)
        return None
    return ("is third-party, pinned by tag %r only with no digest: a tag is mutable. "
            "Append @sha256:<64 hex> resolved from the registry" % tag)


def _helm_image_ref(d):
    repo = d.get("repository")
    if not isinstance(repo, str) or not repo:
        return None
    reg = d.get("registry")
    ref = "%s/%s" % (reg, repo) if isinstance(reg, str) and reg else repo
    tag = d.get("tag")
    digest = d.get("digest")
    if tag is None and not digest:
        return None  # the chart's own default tag applies; not set by this tree
    if tag is not None:
        ref += ":%s" % tag
    if isinstance(digest, str) and digest:
        ref += "@%s" % digest
    return ref


_IMAGE_REFS_MAX_DEPTH = 64


class _EmbeddedRef(str):
    """An image ref found inside a STRING (a ConfigMap value, a helm values block, a
    generator literal or file). kustomize's `images:` transformer rewrites container
    `image` fields, never text inside a string, so such a ref gets no rewrite
    exemption."""


class _AllPairsLoader(yaml.SafeLoader):
    """SafeLoader that keeps every value of a duplicated key. Last-wins would hide an
    earlier `image:` from this check while a consumer with first-wins (or a different
    merge) pulls it; the shadowed values are kept under _DUP_KEYS and walked too."""


_DUP_KEYS = ("duplicate keys",)   # a tuple: no YAML/JSON document can produce this key


def _all_pairs_mapping(loader, node, deep=False):
    loader.flatten_mapping(node)
    out, dups = {}, []
    for key_node, value_node in node.value:
        key = loader.construct_object(key_node, deep=True)
        val = loader.construct_object(value_node, deep=True)
        try:
            hash(key)
        except TypeError:
            key = repr(key)
        if key in out:
            dups.append({key: out[key]})
        out[key] = val
    if dups:
        out[_DUP_KEYS] = dups
    return out


_AllPairsLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG,
                                _all_pairs_mapping)


def _untagged(loader, _suffix, node):
    """A node under a tag PyYAML does not know (`!x`, `!!foo`), built as if untagged.
    go-yaml (helm, kubectl, local-path-provisioner) decodes such a node into its plain
    map / list / string, so refusing it here would let `metadata: !x` hide every image
    in the document from this check while the consumer pulls them (round 5, n5/n9)."""
    if isinstance(node, yaml.MappingNode):
        return _all_pairs_mapping(loader, node)
    if isinstance(node, yaml.SequenceNode):
        return loader.construct_sequence(node, deep=True)
    return loader.construct_scalar(node)


# Known tags (!!binary, !!str, !!int, ...) keep their own constructor: PyYAML looks up
# an exact tag before a multi-constructor prefix.
_AllPairsLoader.add_multi_constructor("!", _untagged)
_AllPairsLoader.add_multi_constructor("tag:", _untagged)


def _json_all_pairs(pairs):
    out, dups = {}, []
    for key, val in pairs:
        if key in out:
            dups.append({key: out[key]})
        out[key] = val
    if dups:
        out[_DUP_KEYS] = dups
    return out


def _parse_embedded(text):
    """The documents a string holds when read as YAML, else as JSON (JSON that PyYAML
    refuses, e.g. a tab between tokens, is still JSON to the consumer); None if
    neither parses."""
    try:
        return list(yaml.load_all(text, Loader=_AllPairsLoader))
    except Exception:
        pass
    try:
        return [json.loads(text, object_pairs_hook=_json_all_pairs)]
    except Exception:
        return None


# Text backstop over every string. It catches a spelling the YAML/JSON readers above
# cannot parse but a consumer's parser (or a shell) can:
#   - a key: `image: x`, `"image":"x"`, `image=x`, an escaped `\"image\":\"x\"`;
#   - the CLI flag in EVERY spelling kubectl accepts: `--image=x`, `--image x`,
#     `--image "x"`, `--image 'x'`, a tab, a backslash-newline continuation;
#   - `kubectl set image <res> <container>=x ...`.
# A value that starts with `$` (a shell/env variable) or `{{` (a template) is
# captured too, so _judge_ref refuses it: the check cannot read what it expands to.
_TEXT_VALUE = r"""(\$[^\s"',;\]\\]*|\{\{|[A-Za-z0-9][A-Za-z0-9._/:@+-]*(?:\{\{|\$)?)"""
_TEXT_IMAGE_RE = re.compile(
    r"""(?i)(?<![A-Za-z0-9_])\\?["']?(?:[A-Za-z0-9]+_)*image(?:_ref|_name)?\\?["']?[ \t]*[:=][ \t]*"""
    # a YAML tag or anchor (`!!str`, `!custom`, `&a`), a block-scalar indicator (`>-`),
    # and the value on the NEXT line: all YAML a consumer reads as `image: <value>`.
    r"""(?:[!&][^\s]*[ \t]+)*(?:[|>][-+0-9]*[ \t]*)?(?:\r?\n[ \t]*)?\\?["']?""" + _TEXT_VALUE)
_TEXT_FLAG_RE = re.compile(
    r"""(?i)(?<![A-Za-z0-9_-])--image(?:[ \t]*=[ \t]*|[ \t]+)\\?["']?""" + _TEXT_VALUE)
_TEXT_SET_IMAGE_RE = re.compile(r"(?i)(?<![A-Za-z0-9_-])set[ \t]+image(?![A-Za-z0-9_-])([^\n]*)")
# kubectl flags of `set image` that take a separate value which is NOT an image.
_SET_IMAGE_VALUE_FLAGS = ("-l", "--selector", "-n", "--namespace", "-f", "--filename",
                          "-o", "--output", "--context", "--kubeconfig", "-k",
                          "--kustomize", "--field-manager", "--template")


_ESCAPE_RE = re.compile(r"\\(?:x([0-9A-Fa-f]{2})|u([0-9A-Fa-f]{4})|U([0-9A-Fa-f]{8})|([0-7]{3}))")


def _unescape(text):
    """`\\x61`, `\\u0061`, `\\U00000061` and octal `\\141` decoded to the character: the
    escapes YAML and JSON double-quoted strings, printf and $'..' shell quoting decode
    before the consumer reads a key or flag. `"im\\x61ge":` is an `image:` key to go-yaml
    and to kubectl's JSON decoder (round 5, n2/n7/n9)."""
    def dec(m):
        code = int(m.group(1) or m.group(2) or m.group(3), 16) if not m.group(4) \
            else int(m.group(4), 8)
        try:
            return chr(code)
        except (ValueError, OverflowError):
            return m.group(0)
    return _ESCAPE_RE.sub(dec, text)


# Inside one shell word, quotes only join the pieces: `--ima""ge`, `--im'a'ge` and
# `--i"mag"e` are all `--image` to the shell (round 5, n8).
_SHELL_JOIN_RE = re.compile(r"""(?<=[A-Za-z0-9_-])(?:""|''|["'])(?=[A-Za-z0-9_-])""")
# A flag whose NAME the shell assembles from quotes, escapes or a variable: what flag
# the program receives cannot be read here, so it is refused (fail closed).
_UNREADABLE_FLAG_RE = re.compile(
    r"""(?<![A-Za-z0-9_-])--[A-Za-z0-9-]*["'\\`$][^\s=;|&)]+""")
# kubectl flags that rewrite the pod spec after --image is applied, so the image the
# pod runs is not the one --image names (round 5, n6/n7): `run/create --overrides`
# (with --override-type json/merge/strategic) and `debug --custom`.
_OVERRIDE_FLAG_RE = re.compile(r"(?<![A-Za-z0-9_-])--(override-type|overrides|custom)(?![A-Za-z0-9_-])")
# A JSON patch op written as text (`kubectl patch --type json -p ...`) onto an image
# path: its value is the image, and it is not written as an `image:` key.
_TEXT_PATCH_IMAGE_RE = re.compile(r"""(?i)["']?path["']?\s*:\s*["']?[^"'\s,}]*image""")


def _text_variants(text):
    joined = re.sub(r"\\\r?\n", " ", text)    # shell line continuations
    out = [joined]
    for v in (_unescape(joined), _SHELL_JOIN_RE.sub("", joined),
              _SHELL_JOIN_RE.sub("", _unescape(joined))):
        if v not in out:
            out.append(v)
    return out


def _text_refusals(text, parsed=False):
    """Reasons a string cannot be read by the text backstop at all (fail closed).
    A JSON-patch op in text is refused only when the string did not parse: a parsed
    op list is read op by op by _image_refs."""
    out = []
    for v in _text_variants(text):
        for m in _UNREADABLE_FLAG_RE.finditer(v):
            out.append("passes a command-line flag whose name is assembled from quotes, "
                       "escapes or a variable (%r), so whether it is --image cannot be read"
                       % m.group(0))
        for m in _OVERRIDE_FLAG_RE.finditer(v):
            out.append("passes kubectl --%s, which rewrites the pod spec after --image, so "
                       "the image the pod runs cannot be read here: write a manifest instead"
                       % m.group(1))
        for m in ([] if parsed else _TEXT_PATCH_IMAGE_RE.finditer(v)):
            out.append("holds a JSON patch op onto an image path (%r); the image it writes "
                       "cannot be read here: set the image in a manifest" % m.group(0))
    return sorted(set(out))


def _text_refs(text):
    """Image refs the text backstop finds in one string (see _TEXT_IMAGE_RE), read in
    every spelling a consumer decodes: as written, with escapes decoded, and with shell
    quote-joins removed."""
    out = []
    for joined in _text_variants(text):
        out.extend(r for r in _text_refs_one(joined) if r not in out)
    return out


def _text_refs_one(joined):
    out = []
    for rx in (_TEXT_IMAGE_RE, _TEXT_FLAG_RE):
        for m in rx.finditer(joined):
            val = m.group(1)
            # `image:\n  repository: x` is a helm image MAP on the next line, not a ref
            # (its keys are read by the YAML walk); a ref never ends in a bare colon.
            if val.endswith(":") and (m.end() == len(joined) or joined[m.end()].isspace()):
                continue
            out.append(val)
    for m in _TEXT_SET_IMAGE_RE.finditer(joined):
        toks = m.group(1).split()
        skip = False
        for i, tok in enumerate(toks):
            if skip:
                skip = False
                continue
            if tok in ("|", "||", "&&", ";", "&") or tok.startswith(("#", ";", "|", "&")):
                break
            if tok.startswith("-"):
                skip = tok in _SET_IMAGE_VALUE_FLAGS
                continue
            if "=" in tok:
                val = tok.split("=", 1)[1].strip("\"'")
                if val:
                    out.append(val)
    return out


_WHERE = [""]   # the file being walked, for findings raised inside _image_refs

# Keys other than `image` whose string value is an image a consumer pulls: CNPG-style
# `imageName`, camelCase `helperImage` / `initImage`, and env-style `HELPER_IMAGE`
# (a ConfigMap read with envFrom, or an env entry's name, see _image_refs).
_IMAGE_KEY_RE = re.compile(r"^(?:imageName|[a-z][A-Za-z0-9]*Image|(?:[A-Z0-9]+_)*IMAGE(?:_REF|_NAME)?)$")

# kind -> the key whose values the API server stores base64-DECODED: the kubelet
# projects a ConfigMap's binaryData and a Secret's data into files as plain bytes, so
# a pod spec base64-encoded there reaches its consumer exactly like a `data:` value.
_BASE64_MAPS = {"ConfigMap": "binaryData", "Secret": "data"}


def _decoded_text(val, what):
    """The UTF-8 text a base64 value (or a YAML !!binary bytes value) holds, or None
    after a finding when it cannot be read: fail closed, never skip."""
    raw = val
    if isinstance(val, str):
        try:
            raw = base64.b64decode(re.sub(r"\s+", "", val), validate=True)
        except (binascii.Error, ValueError) as exc:
            fail("[image-pin]", "%s: %s is not valid base64 (%s), so an image it may carry "
                 "cannot be checked" % (_WHERE[0], what, exc))
            return None
    if not isinstance(raw, (bytes, bytearray)):
        fail("[image-pin]", "%s: %s is a %s, not base64 text, so an image it may carry "
             "cannot be checked" % (_WHERE[0], what, type(val).__name__))
        return None
    try:
        return bytes(raw).decode("utf-8")
    except UnicodeDecodeError:
        fail("[image-pin]", "%s: %s decodes to binary that is not UTF-8 text, so an image "
             "it may carry cannot be checked. Ship text, or keep it out of the tree."
             % (_WHERE[0], what))
        return None


def _helm_tag_only(val):
    """An `image:` map that sets tag or digest but no repository: an override of a
    chart default image whose name this tree does not hold."""
    return (isinstance(val, dict) and not _helm_image_ref(val)
            and (val.get("tag") is not None or val.get("digest") is not None))


class _ContainerRef(str):
    """The `image` of an item of a `containers:` / `initContainers:` list: the only
    field kustomize's `images:` transformer rewrites (measured: kustomize v5.8.1 leaves
    an Argo WorkflowTemplate `container.image`, a `sidecars:` item and any other
    `image:` untouched). Only such a ref may be credited to an `images:` entry."""


_CONTAINER_LIST_KEYS = ("containers", "initContainers")


def _image_refs(node, depth=0, container_item=False):
    """Every image ref set under `node`: any `image:` key (string, YAML !!binary, or a
    helm-style {registry, repository, tag, digest} map), recursing into YAML or JSON
    embedded in ANY string (single-line JSON included) plus a text backstop over the
    string, and into the base64 values of a ConfigMap's binaryData / a Secret's data.
    Nesting past _IMAGE_REFS_MAX_DEPTH is a finding, not a silent stop. A tag-only
    helm image map, an `image:` of any other type and base64 that does not decode to
    text all fail closed."""
    if depth > _IMAGE_REFS_MAX_DEPTH:
        fail("[image-pin]", "a document nests deeper than %d levels; the image refs below "
             "that depth cannot be checked" % _IMAGE_REFS_MAX_DEPTH)
        return
    if isinstance(node, dict):
        # A document under catalog/ that is not a Kubernetes object (no apiVersion) with
        # a top-level string `image:` is a deploy descriptor naming a repository
        # (catalog/*.example.yaml), not something a kubelet pulls. Its nested keys are
        # still walked. Only catalog/: a chart's values.yaml has no apiVersion either,
        # and a template that reads `.Values.image` as a string pulls it.
        descriptor = (depth == 0 and "apiVersion" not in node
                      and _WHERE[0].replace(os.sep, "/").startswith("catalog/"))
        kind = node.get("kind")
        b64key = _BASE64_MAPS.get(kind) if isinstance(kind, str) else None
        op_path = node.get("path")
        if isinstance(node.get("op"), str) and isinstance(op_path, str) \
                and op_path.rstrip("/").rsplit("/", 1)[-1].lower().endswith("image") \
                and "value" in node:
            # A JSON-patch op held as data (a ConfigMap a Job feeds to `kubectl patch`):
            # the value it writes onto an image path is an image.
            val = node["value"]
            if isinstance(val, str):
                # A patch FILE kustomize applies before its images: rewrite gets the
                # same credit as the container field it writes; inside a string the
                # caller re-wraps it as _EmbeddedRef (no credit).
                yield (_ContainerRef(val) if re.search(
                    r"/(?:containers|initContainers)/[^/]+/image$", op_path) else val)
            elif not isinstance(val, dict):
                fail("[image-pin]", "%s: a JSON-patch op onto %s writes %r, not an image "
                     "string" % (_WHERE[0], op_path, val))
        for key, val in node.items():
            if key == "image" and descriptor and isinstance(val, str):
                continue
            if b64key and key == b64key and isinstance(val, dict):
                for k, v in val.items():
                    text = _decoded_text(v, "%s %s key %r" % (kind, key, k))
                    if text is not None:
                        for ref in _image_refs(text, depth + 2):
                            yield _EmbeddedRef(ref)
                continue
            if key != "image" and isinstance(key, str) and _IMAGE_KEY_RE.match(key) \
                    and isinstance(val, str):
                yield _EmbeddedRef(val)
                continue
            if key == "value" and isinstance(val, str) and isinstance(node.get("name"), str) \
                    and _IMAGE_KEY_RE.match(node["name"]):
                yield _EmbeddedRef(val)
                continue
            if key == "image":
                if isinstance(val, str):
                    yield _ContainerRef(val) if container_item else val
                    continue
                if isinstance(val, (bytes, bytearray)):
                    text = _decoded_text(val, "a !!binary `image:` value")
                    if text is not None:
                        yield _EmbeddedRef(text)
                    continue
                if isinstance(val, dict):
                    tag = val.get("tag")
                    if tag is not None and not isinstance(tag, str):
                        fail("[image-pin]",
                             "%s: a helm image map sets tag %r, which YAML read as a %s, not "
                             "a string: quote it (an unquoted 1.30 becomes 1.3)"
                             % (_WHERE[0], tag, type(tag).__name__))
                    ref = _helm_image_ref(val)
                    if ref is not None:
                        yield ref
                    elif isinstance(val.get("repository"), str) and val.get("repository"):
                        fail("[image-pin]",
                             "%s: a helm image map sets repository %r but no tag or digest: "
                             "the chart's own default tag is pulled for an image this tree "
                             "names, and that tag cannot be seen here (n3). Set tag AND digest."
                             % (_WHERE[0], val.get("repository")))
                    elif _helm_tag_only(val):
                        fail("[image-pin]",
                             "%s: a helm image map %r sets a tag/digest but no repository: "
                             "it overrides a chart-default image this check cannot see, so "
                             "the ref it pulls cannot be judged. Set `repository` too."
                             % (_WHERE[0], val))
                else:
                    fail("[image-pin]", "%s: an `image:` value %r is a %s, not a string or "
                         "an image map, so the ref it pulls cannot be judged"
                         % (_WHERE[0], val, type(val).__name__))
                    continue
            if key in _CONTAINER_LIST_KEYS and isinstance(val, list):
                for item in val:
                    yield from _image_refs(item, depth + 2, container_item=True)
                continue
            yield from _image_refs(val, depth + 1)
    elif isinstance(node, list):
        seen = set()
        for item in node:
            for ref in _image_refs(item, depth + 1):
                seen.add(ref)
                yield ref
        # An argv list (`command:` / `args:`): a flag and its value are separate items,
        # `["--image", "busybox:latest"]`, so the items are also read joined (n13).
        words = [x for x in node if isinstance(x, str)]
        if len(words) > 1:
            for ref in _image_refs(" ".join(words), depth + 1):
                if ref not in seen:
                    seen.add(ref)
                    yield _EmbeddedRef(ref)
    elif isinstance(node, (bytes, bytearray)):
        text = _decoded_text(node, "a !!binary value")
        if text is not None:
            for ref in _image_refs(text, depth + 1):
                yield _EmbeddedRef(ref)
    elif isinstance(node, str):
        seen = set()
        subs = _parse_embedded(node) if ":" in node else None
        for sub in subs or []:
            if isinstance(sub, (dict, list, bytes)):
                for ref in _image_refs(sub, depth + 1):
                    seen.add(ref)
                    yield _EmbeddedRef(ref)
        parsed = any(isinstance(sub, (dict, list)) for sub in subs or [])
        for why in _text_refusals(node, parsed):
            fail("[image-pin]", "%s: a string %s." % (_WHERE[0], why))
        for ref in _text_refs(node):
            if ref not in seen:
                seen.add(ref)
                yield _EmbeddedRef(ref)


def _load_all(path):
    """Every document of a file, lists included (a JSON6902 patch file is a list)."""
    return [d for d in yaml.safe_load_all(open(path, encoding="utf-8")) if d is not None]


def _patch_objects(doc, d, where):
    """Yield the parsed objects of every patch a kustomize doc applies; refuse what cannot be read."""
    for key in ("patches", "patchesJson6902", "patchesStrategicMerge"):
        items = doc.get(key) or []
        if not isinstance(items, list):
            fail("[image-pin]", "%s: `%s:` is not a list" % (where, key))
            continue
        for item in items:
            texts = []
            if isinstance(item, str):
                p = os.path.join(d, item)
                if "\n" not in item and os.path.isfile(p):
                    texts.append(("file " + item, None, p))
                else:
                    texts.append(("inline", item, None))
            elif isinstance(item, dict):
                if isinstance(item.get("patch"), str):
                    texts.append(("inline", item["patch"], None))
                if isinstance(item.get("path"), str):
                    texts.append(("file " + item["path"], None, os.path.join(d, item["path"])))
                if not texts:
                    fail("[image-pin]", "%s: a `%s:` entry has neither patch nor path: %r"
                         % (where, key, item))
            for label, text, path in texts:
                try:
                    objs = ([o for o in yaml.safe_load_all(text) if o is not None]
                            if path is None else _load_all(path))
                except Exception as exc:
                    fail("[image-pin]", "%s: %s patch (%s) cannot be read (%s), so the image "
                         "it may set cannot be checked" % (where, key, label, exc))
                    continue
                for o in objs:
                    yield o


def _patch_image_refs(obj, where):
    """Image refs a parsed patch sets. A JSON6902 op list is read op by op."""
    if isinstance(obj, list) and all(isinstance(o, dict) and "op" in o for o in obj):
        for op in obj:
            path = str(op.get("path", ""))
            last = path.rstrip("/").rsplit("/", 1)[-1]
            kind = str(op.get("op", "")).lower()
            if kind in ("copy", "move"):
                if "image" in path.lower() or "image" in str(op.get("from", "")).lower() \
                        or last in ("containers", "initContainers", "ephemeralContainers") \
                        or last.isdigit() or last == "-":
                    fail("[image-pin]", "%s: a JSON6902 `%s` onto %s takes its value from "
                         "elsewhere in the object, so the image it sets cannot be checked"
                         % (where, kind, path))
                continue
            if kind not in ("add", "replace"):
                continue
            val = op.get("value")
            if last == "image":
                if isinstance(val, str):
                    yield (_ContainerRef(val) if re.search(
                        r"/(?:containers|initContainers)/[^/]+/image$", path) else val)
                elif isinstance(val, dict) and _helm_image_ref(val) is not None:
                    yield _helm_image_ref(val)
                else:
                    fail("[image-pin]", "%s: a JSON6902 `%s` of %s sets %r, not an image "
                         "string" % (where, kind, path, val))
            else:
                yield from _image_refs(val, 1)  # a patch value, never a descriptor
    else:
        yield from _image_refs(obj, 1)


def _replacement_targets_image(item):
    for t in item.get("targets") or []:
        if not isinstance(t, dict):
            continue
        paths = t.get("fieldPaths") or []
        if isinstance(t.get("fieldPath"), str):
            paths = list(paths) + [t["fieldPath"]]
        if any("image" in str(fp).lower() for fp in paths):
            return True
    return False


def _check_replacements(doc, d, where):
    for item in doc.get("replacements") or []:
        reps = [item]
        if isinstance(item, dict) and isinstance(item.get("path"), str):
            try:
                reps = []
                for o in _load_all(os.path.join(d, item["path"])):
                    reps.extend(o if isinstance(o, list) else [o])
            except Exception as exc:
                fail("[image-pin]", "%s: replacements file %s cannot be read (%s), so the "
                     "image it may set cannot be checked" % (where, item["path"], exc))
                continue
        for r in reps:
            if isinstance(r, dict) and _replacement_targets_image(r):
                fail("[image-pin]", "%s: a `replacements:` entry writes an image field (%r); "
                     "the value comes from another object at build time and cannot be "
                     "checked here. Set the image with an `images:` entry instead." % (where, r))


def _argo_kustomize_blocks(node, depth=0):
    if depth > 12:
        return
    if isinstance(node, dict):
        for key, val in node.items():
            if key == "kustomize" and isinstance(val, dict):
                yield val
            yield from _argo_kustomize_blocks(val, depth + 1)
    elif isinstance(node, list):
        for item in node:
            yield from _argo_kustomize_blocks(item, depth + 1)


def _generator_texts(doc, d, where):
    """(label, text) for every value a configMapGenerator / secretGenerator writes into
    the cluster: `literals` values, `files` contents and `envs` values. A ConfigMap
    value is a FILE its consumer parses (local-path-provisioner reads helperPod.yaml as
    a pod spec), so it is read like any other embedded string. A file that is missing
    or unreadable fails closed."""
    for key in ("configMapGenerator", "secretGenerator"):
        gens = doc.get(key) or []
        if not isinstance(gens, list):
            fail("[image-pin]", "%s: `%s:` is not a list" % (where, key))
            continue
        for g in gens:
            if not isinstance(g, dict):
                fail("[image-pin]", "%s: a `%s:` entry is not a map: %r" % (where, key, g))
                continue
            gname = g.get("name", "?")
            for lit in g.get("literals") or []:
                val = str(lit).split("=", 1)[-1]
                yield "%s %s literal" % (key, gname), val
                stripped = val.strip()
                if len(stripped) > 1 and stripped[0] == stripped[-1] and stripped[0] in "\"'":
                    yield "%s %s literal" % (key, gname), stripped[1:-1]
            envs = list(g.get("envs") or [])
            if isinstance(g.get("env"), str):
                envs.append(g["env"])
            for kind, items in (("file", g.get("files") or []), ("env file", envs)):
                for f in items:
                    rel = str(f).split("=", 1)[-1]
                    path = os.path.join(d, rel)
                    try:
                        text = open(path, encoding="utf-8").read()
                    except Exception as exc:
                        fail("[image-pin]", "%s: `%s` %s %s cannot be read (%s), so an "
                             "image it may carry cannot be checked" % (where, key, kind, rel, exc))
                        continue
                    if kind == "file":
                        yield "%s %s file %s" % (key, gname, rel), text
                        continue
                    for line in text.splitlines():
                        line = line.strip()
                        if line and not line.startswith("#"):
                            yield "%s %s env file %s" % (key, gname, rel), line.split("=", 1)[-1]


def _argo_helm_blocks(node, depth=0):
    if depth > 12:
        return
    if isinstance(node, dict):
        for key, val in node.items():
            if key == "helm" and isinstance(val, dict):
                yield val
            yield from _argo_helm_blocks(val, depth + 1)
    elif isinstance(node, list):
        for item in node:
            yield from _argo_helm_blocks(item, depth + 1)


_HELM_IMAGEISH_RE = re.compile(r"image|tag|digest|repositor|registry", re.I)
_HELM_SEGMENT_RE = re.compile(r"^([^\[\]]*)((?:\[\d+\])*)$")


def _helm_param_unsafe(name):
    """True if a helm parameter NAME holds an unescaped `,` or `=`. Argo CD passes
    `--set <name>=<value>` and escapes commas in the value only, so helm splits such a
    name into SEVERAL assignments: `image.tag=latest,image.pullPolicy` sets image.tag
    (n14)."""
    return bool(re.search(r"(?<!\\)[,=]", name))


def _helm_param_path(name):
    """`a.b[0].c` / `a\\.b` (helm --set syntax) -> ["a", "b", 0, "c"], or None."""
    segs, cur, i = [], "", 0
    while i < len(name):
        if name[i] == "\\" and i + 1 < len(name):
            cur += name[i + 1]
            i += 2
            continue
        if name[i] == ".":
            segs.append(cur)
            cur = ""
        else:
            cur += name[i]
        i += 1
    segs.append(cur)
    out = []
    for seg in segs:
        m = _HELM_SEGMENT_RE.match(seg)
        if not m or not m.group(1):
            return None
        out.append(m.group(1))
        out.extend(int(x) for x in re.findall(r"\[(\d+)\]", m.group(2)))
    return out


def _helm_set(tree, path, value):
    node = tree
    for i, seg in enumerate(path):
        last = i == len(path) - 1
        nxt = None if last else ([] if isinstance(path[i + 1], int) else {})
        if isinstance(seg, int):
            if not isinstance(node, list):
                return False
            while len(node) <= seg:
                node.append({} if nxt is None else type(nxt)())
            if last:
                node[seg] = value
            elif not isinstance(node[seg], (dict, list)):
                node[seg] = nxt
            node = node[seg]
        else:
            if not isinstance(node, dict):
                return False
            if last:
                node[seg] = value
            elif not isinstance(node.get(seg), (dict, list)):
                node[seg] = nxt
            node = node[seg]
    return True


def _helm_override_refs(blk, where):
    """Image refs an Argo helm source's `parameters:` produce. Argo applies parameters
    on top of values/valuesObject (helm --set), so each is merged onto the values the
    tree sets and the refs that merge CHANGES are returned for judging. Values that
    come from files (`valueFiles`, `fileParameters`) are not in this tree: fail closed."""
    for key in ("valueFiles", "fileParameters"):
        if blk.get(key):
            fail("[image-pin]", "%s: an Argo helm source sets `%s:`, values this check "
                 "cannot read (they may set an image). Inline them in helm.values."
                 % (where, key))
    params = blk.get("parameters") or []
    if not params:
        return []
    if not isinstance(params, list):
        fail("[image-pin]", "%s: helm `parameters:` is not a list" % where)
        return []
    base = {}
    vals = blk.get("values")
    if isinstance(vals, str):
        docs = _parse_embedded(vals) or []
        if docs and isinstance(docs[0], dict):
            base = docs[0]
    elif isinstance(vals, dict):
        base = vals
    merged = copy.deepcopy(base)
    if isinstance(blk.get("valuesObject"), dict):
        merged.update(copy.deepcopy(blk["valuesObject"]))
    before = set(_image_refs(copy.deepcopy(merged), 1))
    for prm in params:
        name = prm.get("name") if isinstance(prm, dict) else None
        if isinstance(name, str) and _helm_param_unsafe(name):
            fail("[image-pin]", "%s: helm parameter name %r holds an unescaped `,` or `=`; "
                 "helm splits it into several assignments this check cannot read "
                 "(write one parameter per value)" % (where, name))
            continue
        path = _helm_param_path(name) if isinstance(name, str) else None
        if path is None or not _helm_set(merged, path, prm.get("value")):
            if not isinstance(name, str) or _HELM_IMAGEISH_RE.search(name):
                fail("[image-pin]", "%s: helm parameter %r cannot be applied to the values "
                     "this check reads, so the image it may set cannot be judged" % (where, prm))
    return [r for r in _image_refs(merged, 1) if r not in before]


# The renders below are OFFLINE BY CONSTRUCTION. `kubectl kustomize` fetches a remote
# `resources:` entry (git or https) and `helm` can reach a chart repository; measured
# 2026-10-29, a remote resource on an unroutable address held ONE kustomize render for
# 30-57 s, and the gate renders ~90 directories. The static reader already refuses a
# remote resource, so the render has nothing to gain from the network: every proxy
# variable points at a closed loopback port (the Go and git HTTP clients refuse in
# milliseconds), git may use only the file transport, nothing prompts, and KUBECONFIG
# is the null device so neither tool can ever reach whatever cluster the caller's
# context names (on a dev box that is a live cluster).
_OFFLINE_PROXY = "http://127.0.0.1:9"
# What a refused fetch prints: the proxy dial (Go) and git's transport refusal.
_OFFLINE_MARKERS = ("proxyconnect", "127.0.0.1:9", "not allowed")
RENDER_TIMEOUT = 60


def _offline_env():
    env = dict(os.environ)
    for k in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy",
              "all_proxy"):
        env[k] = _OFFLINE_PROXY
    env.update(NO_PROXY="", no_proxy="", GIT_ALLOW_PROTOCOL="file", GIT_TERMINAL_PROMPT="0",
               GIT_CONFIG_NOSYSTEM="1", KUBECONFIG=os.devnull)
    return env


def _render_failure(tool, label, exc_or_stderr):
    """One clear [image-pin] finding for a render that failed or did not finish."""
    if isinstance(exc_or_stderr, subprocess.TimeoutExpired):
        why = ("did not finish within %ds; the render is offline, so this is a hang, not "
               "a slow network" % RENDER_TIMEOUT)
    elif isinstance(exc_or_stderr, Exception):
        why = "did not run (%s)" % exc_or_stderr
    else:
        text = " ".join(exc_or_stderr.split())
        hit = min([i for i in (text.find(t) for t in _OFFLINE_MARKERS) if i >= 0], default=-1)
        if hit >= 0:
            why = ("failed: it reached for the NETWORK (a remote resource or chart "
                   "repository), which the render refuses by policy; vendor it into the "
                   "tree. (%s)" % text[max(0, hit - 160):hit + 80])
        else:
            why = "failed: %s" % (exc_or_stderr.strip().splitlines() or ["?"])[-1][-300:]
    fail("[image-pin]", "%s: `%s` %s, so what it ships cannot be checked" % (label, tool, why))


def _render_refs(root):
    """(refs-by-dir, reason-not-run). Renders every Kustomization directory with kubectl."""
    if os.environ.get("HUGMESH_IMAGE_PIN_RENDER", "1") == "0":
        return None, "HUGMESH_IMAGE_PIN_RENDER=0"
    kubectl = shutil.which("kubectl")
    if not kubectl:
        return None, "kubectl not on PATH"
    dirs = set()
    for path in yaml_files(root):
        if os.path.basename(path) in ("kustomization.yaml", "kustomization.yml") and not any(
                doc.get("kind") == "Component" for doc in docs_of(path)):
            dirs.add(os.path.dirname(path))
    out = {}
    env = _offline_env()
    for d in sorted(dirs):
        try:
            r = subprocess.run([kubectl, "kustomize", d], capture_output=True, text=True,
                               timeout=RENDER_TIMEOUT, env=env, stdin=subprocess.DEVNULL)
        except Exception as exc:
            _render_failure("kubectl kustomize", os.path.relpath(d, root), exc)
            continue
        if r.returncode != 0:
            _render_failure("kubectl kustomize", os.path.relpath(d, root), r.stderr)
            continue
        refs = []
        _WHERE[0] = "%s (rendered by kubectl kustomize)" % os.path.relpath(d, root)
        for doc in yaml.safe_load_all(r.stdout):
            if isinstance(doc, (dict, list)):
                refs.extend(_image_refs(doc))
        out[d] = refs
    return out, None


_MANIFEST_EXTS = (".yaml", ".yml", ".json")
# Argo CD directory sources also evaluate Jsonnet; this check cannot.
_UNREADABLE_MANIFEST_EXTS = (".jsonnet", ".libsonnet")


def _in_chart_templates(dirpath):
    return (os.sep + "charts" + os.sep in dirpath + os.sep
            and "templates" in dirpath.split(os.sep))


def _pin_files(root):
    """Every file the cluster can be handed as a manifest: an Argo CD directory source
    (the apps/ root is `directory: recurse: true`) applies .yaml, .yml AND .json, so
    JSON is read here too. Jsonnet fails closed. Chart templates are Go templates and
    are read by _chart_template_refs instead."""
    for dirpath, _dirnames, filenames in os.walk(root):
        if _in_chart_templates(dirpath):
            continue
        for name in sorted(filenames + [x for x in _dirnames
                                        if os.path.islink(os.path.join(dirpath, x))]):
            path = os.path.join(dirpath, name)
            low = name.lower()
            if os.path.islink(path):
                fail("[image-pin]", "%s: a symlink. Argo CD and kustomize may follow it to "
                     "manifests this walk does not read; commit the file itself"
                     % os.path.relpath(path, root))
            elif low.endswith(_UNREADABLE_MANIFEST_EXTS):
                fail("[image-pin]", "%s: a Jsonnet file, which an Argo CD directory source "
                     "evaluates and this check cannot; write the manifest as YAML or JSON"
                     % os.path.relpath(path, root))
            elif low.endswith(_MANIFEST_EXTS):
                yield path


def _pin_docs(path, root):
    """The documents of one manifest file. YAML via docs_of (a YAML file that does not
    parse is already a [yaml-parse] finding); JSON (one object, or an array of them, as
    Argo reads it) with every duplicated key kept. A JSON file that does not parse fails
    closed."""
    if not path.lower().endswith(".json"):
        return docs_of(path)
    try:
        doc = json.loads(open(path, encoding="utf-8").read(), object_pairs_hook=_json_all_pairs)
    except Exception as exc:
        fail("[image-pin]", "%s: JSON that does not parse (%s); an Argo directory source "
             "would refuse or misread it, and the images in it cannot be checked"
             % (os.path.relpath(path, root), str(exc)[:120]))
        return []
    if isinstance(doc, list):
        return [d for d in doc if isinstance(d, dict)] + (
            [{"items": [d for d in doc if not isinstance(d, dict)]}]
            if any(not isinstance(d, dict) for d in doc) else [])
    return [doc] if isinstance(doc, dict) else []


def _resource_file_docs(path, rel):
    """A file a kustomization lists under resources: that the walk above does not read
    (an extension other than .yaml/.yml/.json, or a path outside this tree). kustomize
    reads it as YAML whatever its name, so it is read the same way; a file that does not
    parse fails closed."""
    try:
        return [d for d in yaml.load_all(open(path, encoding="utf-8"), Loader=_AllPairsLoader)
                if d is not None]
    except Exception as exc:
        fail("[image-pin]", "%s: kustomize resource %s does not parse as YAML (%s), so the "
             "images it may set cannot be checked"
             % (rel, path, str(exc).replace("\n", " ")[:120]))
        return []


# A chart template `image:` line built ONLY from `.Values.<...>.image.{registry,
# repository,tag,digest}`: what it renders is the chart's values.yaml image map (walked
# by _image_refs) as overridden by the Argo app's values (walked too), so it is judged
# there. Any other template expression on an image line fails closed.
_VALUES_IMAGE_LINE_RE = re.compile(
    r"""^\s*(?:-\s+)?image:\s*(["']?)((?:\{\{-?\s*\.Values(?:\.[A-Za-z0-9_]+)*\.image\."""
    r"""(?:registry|repository|tag|digest)\s*-?\}\}|[:/@])+)\1\s*(?:#.*)?$""")


_TPL_ACTION_RE = re.compile(r"\{\{(.*?)\}\}", re.S)
_TPL_LITERAL_RE = re.compile(r'"(?:\\.|[^"\\])*"|`[^`]*`')
# The template functions and keywords an in-tree chart may use. Each either passes
# a value through unchanged, picks one of several, indents it, or aborts. Anything
# else (tpl, fromYaml, b64dec, replace, cat, lookup, dict, ...) can build or decode an
# image key or ref that neither the text read nor one render can see: refused.
_TPL_ALLOWED_FUNCS = frozenset("""
    if else end range with define include template block toYaml nindent indent quote
    squote default required not eq ne lt le gt ge and or has list ternary printf print
    fail sha256sum trunc trimSuffix empty nil true false len index
""".split())
# Render state the gate's `helm template` cannot reproduce the way Argo CD does (it
# passes the destination namespace, the cluster's --api-versions and --kube-version):
# a branch on it can show the gate one manifest and the cluster another (n1).
_TPL_RENDER_STATE_RE = re.compile(
    r"\.(?:Capabilities|Release\.(?:Namespace|IsInstall|IsUpgrade|Revision|Service))\b")
_TPL_IDENT_RE = re.compile(r"(?<![.$\w])[A-Za-z_]\w*")
_TPL_TOKEN_RE = re.compile(r'"(?:\\.|[^"\\])*"|`[^`]*`|\(|\)|\||[^\s()|]+')


def _tpl_print_operands(body):
    """The most non-literal operands any print/printf/println call in one action takes."""
    toks = _TPL_TOKEN_RE.findall(body)
    worst = 0
    for i, t in enumerate(toks):
        if t not in ("print", "printf", "println"):
            continue
        depth, n, j = 0, 0, i + 1
        while j < len(toks):
            u = toks[j]
            if u == "(":
                if depth == 0:
                    n += 1
                depth += 1
            elif u == ")":
                if depth == 0:
                    break
                depth -= 1
            elif u == "|" and depth == 0:
                break
            elif depth == 0 and u[0] not in "\"`":
                n += 1
            j += 1
        worst = max(worst, n)
    return worst


def _template_refusals(text):
    """Reasons a chart template cannot be read as text with certainty (fail closed).
    The text read sees every branch of every `if`, so a condition hides nothing from
    it; what it cannot see is text a template action ASSEMBLES: a key split by an
    action (`ima{{""}}ge:`), a key that is an action, a YAML-escaped key, a string
    literal carrying YAML structure, or a function that builds or decodes text."""
    out = []
    spliced = set()
    for m in _TPL_ACTION_RE.finditer(text):
        # The character the action's output (or, for a control action, the text it
        # trims up to) is joined to on each side: `{{-` / `-}}` trim whitespace,
        # newlines included, so `ima\n{{- "" -}}\nge:` is `image:` too.
        left = text[:m.start()]
        right = text[m.end():]
        if m.group(0).startswith("{{-"):
            left = left.rstrip()
        if m.group(0).endswith("-}}"):
            right = right.lstrip()
        lw = bool(re.match(r"\w", left[-1:]))
        rw = bool(re.match(r"\w", right[:1]))
        body = m.group(1).strip("- \t\n")
        control = bool(re.match(r"(?:if|else|end|range|with|define|block|break|continue)\b|/\*|\$\w*\s*:?=", body))
        if not ((lw and rw) if control else (lw or rw)):
            continue
        line = text.count("\n", 0, m.start()) + 1
        if line in spliced:
            continue
        spliced.add(line)
        out.append("line %d: a template action joined to a word (%r) assembles a key or "
                   "value the text read cannot see" % (line, text[max(0, m.start() - 12):m.end() + 12]))
    blanked = _TPL_ACTION_RE.sub("\x00", text)
    for lineno, line in enumerate(blanked.splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue   # a YAML comment line: an action there is not a key
        key = re.match(r"^\s*(?:-\s+)*(.*?):(?:\s|$)", line)
        if key and "\x00" in key.group(1):
            out.append("line %d: a YAML key written by a template action" % lineno)
        if re.search(r'"[^"\n]*\\[^"\n]*"\s*:(?:\s|$)', line):
            out.append("line %d: a YAML key spelled with a backslash escape" % lineno)
    for m in _TPL_ACTION_RE.finditer(text):
        body = re.sub(r"/\*.*?\*/", "", m.group(1), flags=re.S)
        line = text.count("\n", 0, m.start()) + 1
        if _TPL_RENDER_STATE_RE.search(body):
            out.append("line %d: the action %r reads render state (namespace, API versions, "
                       "install/upgrade) that the gate's helm render cannot reproduce"
                       % (line, m.group(0)[:80]))
        for lit in _TPL_LITERAL_RE.findall(body):
            if lit.startswith("`") or re.search(r"[:\n\\]|%[cU]", lit[1:-1]):
                out.append("line %d: the string literal %r in a template action may carry "
                           "YAML structure (a colon, newline, escape or %%c)" % (line, lit[:60]))
        bare = _TPL_LITERAL_RE.sub('""', body)
        for ident in _TPL_IDENT_RE.findall(bare):
            if ident not in _TPL_ALLOWED_FUNCS:
                out.append("line %d: template function %r is not one this check models "
                           "(it may build or decode an image)" % (line, ident))
        if _tpl_print_operands(body) > 1:
            out.append("line %d: print/printf joins more than one value (%r), which can "
                       "assemble a key or ref from pieces" % (line, m.group(0)[:80]))
    return out


def _chart_template_refs(root, structured):
    """[(rel, refs)] for every file of an in-tree chart (a directory holding Chart.yaml)
    that the manifest walk does not read structurally (`structured`): its templates/
    (helm renders them and Argo applies the result), helpers, and files a template can
    embed with .Files.Get. A literal image there, or a `--image` in a script a template
    ships, is pulled. Read by text: a line whose image comes only from
    `.Values.*.image.*` is judged through the values; every other ref is judged here,
    and a ref built by any other template expression is refused."""
    out = []
    chart_roots = [d for d, _ds, fs in os.walk(root) if "Chart.yaml" in fs]
    for dirpath, _dirnames, filenames in os.walk(root):
        if not any(dirpath == c or dirpath.startswith(c + os.sep) for c in chart_roots):
            continue
        for name in sorted(filenames):
            path = os.path.join(dirpath, name)
            if os.path.abspath(path) in structured:
                continue
            rel = os.path.relpath(path, root)
            try:
                text = open(path, encoding="utf-8").read()
            except Exception as exc:
                fail("[image-pin]", "%s: chart template cannot be read (%s)" % (rel, exc))
                continue
            if "templates" in os.path.relpath(dirpath, root).split(os.sep):
                for why in _template_refusals(text):
                    fail("[image-pin]", "%s (chart template): %s" % (rel, why))
            for why in _text_refusals(text):
                fail("[image-pin]", "%s (chart file): a string %s." % (rel, why))
            kept = []
            for line in text.splitlines():
                m = _VALUES_IMAGE_LINE_RE.match(line)
                if m and ".image.repository" in m.group(2):
                    continue
                kept.append(line)
            out.append((rel, [_EmbeddedRef(r) for r in _text_refs("\n".join(kept))]))
    return out


_THIS_REPO_RE = re.compile(r"(?i)[:/]hugmesh/hugmesh-generator(?:\.git)?/?$")
_TEMPLATE_KEY_RE = re.compile(r"\{\{-?\s*\.?([A-Za-z0-9_.]+)\s*-?\}\}")


def _argo_source_nodes(node, depth=0):
    """Every Argo source map (repoURL + path/chart) under an Application or the template
    of an ApplicationSet."""
    if depth > 16:
        return
    if isinstance(node, dict):
        if "repoURL" in node and ("path" in node or "chart" in node):
            yield node
        for val in node.values():
            yield from _argo_source_nodes(val, depth + 1)
    elif isinstance(node, list):
        for item in node:
            yield from _argo_source_nodes(item, depth + 1)


def _check_argo_source_paths(doc, rel):
    """This check reads specs/cluster only, so an Argo source in THIS repo whose path
    leaves specs/cluster hands the cluster manifests nobody judged: refuse it. A
    templated path (an ApplicationSet) is resolved against every list-generator element;
    a templated path any other generator fills cannot be read and is refused."""
    if doc.get("kind") not in ("Application", "ApplicationSet"):
        return
    elements = None
    if doc.get("kind") == "ApplicationSet":
        gens = (doc.get("spec") or {}).get("generators") or []
        if all(isinstance(g, dict) and set(g) - {"selector"} == {"list"} for g in gens) and gens:
            elements = [e for g in gens for e in (g["list"].get("elements") or [])]
    for src in _argo_source_nodes(doc.get("spec")):
        repo = str(src.get("repoURL") or "")
        if "path" not in src or not _THIS_REPO_RE.search(repo):
            continue
        path = str(src.get("path") or "")
        paths = [path]
        if "{{" in path:
            if elements is None:
                fail("[image-pin]", "%s: an Argo source in this repo with the templated path "
                     "%r filled by a non-list generator: what it applies cannot be read here"
                     % (rel, path))
                continue
            paths = []
            for e in elements:
                sub = _TEMPLATE_KEY_RE.sub(
                    lambda m: str(e.get(m.group(1))) if isinstance(e, dict)
                    and m.group(1) in e else m.group(0), path)
                paths.append(sub)
        for pth in paths:
            norm = os.path.normpath(pth.strip("/")).replace(os.sep, "/")
            if "{{" in pth or not (norm == "specs/cluster" or norm.startswith("specs/cluster/")):
                fail("[image-pin]", "%s: an Argo source in this repo applies %r, outside "
                     "specs/cluster, so the images it sets are never checked. Move the "
                     "manifests under specs/cluster." % (rel, pth))


# Keys of an Argo CD source's kustomize / helm block. An unknown key may change what
# is rendered in a way this check does not model, so it is refused, not ignored.
_ARGO_KUSTOMIZE_KEYS = frozenset("""
    images patches components commonLabels commonAnnotations commonAnnotationsEnvsubst
    forceCommonLabels forceCommonAnnotations namePrefix nameSuffix namespace replicas
    version kubeVersion apiVersions labelWithoutSelector labelIncludeTemplates
""".split())
_ARGO_HELM_KEYS = frozenset("""
    values valuesObject parameters releaseName valueFiles fileParameters passCredentials
    ignoreMissingValueFiles skipCrds skipSchemaValidation skipTests version namespace
    kubeVersion apiVersions
""".split())


def _check_argo_source_fields(doc, rel, root):
    """What an Argo source can add beyond the tree this check reads (round 5):
    a revision of THIS repo other than main (n11: the cluster applies a commit or a
    branch nobody judged here), kustomize `components:` outside specs/cluster (n10), a
    config-management plugin or Jsonnet, and kustomize/helm keys this check does not
    model. A list ApplicationSet is checked per element; another generator's template
    is checked as written."""
    if doc.get("kind") not in ("Application", "ApplicationSet"):
        return
    apps = list(_argo_apps(doc, rel, root=root))
    if doc.get("kind") == "ApplicationSet" and not apps:
        apps = [doc.get("spec", {}).get("template") or {}]
    for app in apps:
        for src in _argo_source_nodes(app.get("spec") if isinstance(app, dict) else None):
            this_repo = bool(_THIS_REPO_RE.search(str(src.get("repoURL") or "")))
            if this_repo:
                rev = str(src.get("targetRevision") or "HEAD").strip()
                if rev not in ("main", "HEAD"):
                    fail("[image-pin]", "%s: an Argo source in this repo pins targetRevision "
                         "%r. The cluster then applies that commit or branch, not the tree "
                         "this check read: use `main`." % (rel, rev))
            if src.get("plugin") is not None:
                fail("[image-pin]", "%s: an Argo source uses a config-management `plugin:`, "
                     "whose output (and every image in it) this check cannot read" % rel)
            dirb = src.get("directory")
            if isinstance(dirb, dict) and dirb.get("jsonnet"):
                fail("[image-pin]", "%s: an Argo directory source sets `jsonnet:`, which this "
                     "check cannot evaluate" % rel)
            kz = src.get("kustomize")
            if isinstance(kz, dict):
                for key in sorted(set(kz) - _ARGO_KUSTOMIZE_KEYS):
                    fail("[image-pin]", "%s: Argo kustomize key %r is not one this check "
                         "models; it may change the images rendered" % (rel, key))
                base = _argo_chart_key(src)
                for comp in kz.get("components") or []:
                    target = None
                    if base is not None and isinstance(comp, str):
                        norm = posixpath.normpath(posixpath.join("/specs/cluster", base, comp))
                        if norm.startswith("/specs/cluster/"):
                            target = os.path.join(root, norm[len("/specs/cluster/"):])
                    if target is None or not os.path.isdir(target):
                        fail("[image-pin]", "%s: Argo kustomize component %r is not a directory "
                             "under specs/cluster of this repo, so the patches and images it "
                             "applies are never read here" % (rel, comp))
            hb = src.get("helm")
            if isinstance(hb, dict):
                for key in sorted(set(hb) - _ARGO_HELM_KEYS):
                    fail("[image-pin]", "%s: Argo helm key %r is not one this check models; it "
                         "may change the images rendered" % (rel, key))
                vals = hb.get("values")
                if isinstance(vals, str) and vals.strip():
                    parsed = _parse_embedded(vals)
                    if not parsed or not isinstance(parsed[0], (dict, type(None))):
                        fail("[image-pin]", "%s: Argo helm.values does not parse as a YAML "
                             "map here, so the images it sets cannot be read (helm may read "
                             "it differently)" % rel)


def _argo_sources(doc):
    spec = doc.get("spec") if isinstance(doc.get("spec"), dict) else {}
    srcs = []
    if isinstance(spec.get("source"), dict):
        srcs.append(spec["source"])
    srcs.extend(x for x in spec.get("sources") or [] if isinstance(x, dict))
    return srcs


def _argo_chart_key(src):
    """The specs/cluster-relative path an Argo source in THIS repo applies, cleaned the
    way Argo cleans it (filepath.Join: `./specs/cluster/x/` is `specs/cluster/x`, n3);
    None for another repo or no path."""
    if "path" not in src or not _THIS_REPO_RE.search(str(src.get("repoURL") or "")):
        return None
    norm = posixpath.normpath("/" + str(src.get("path") or "").replace("\\", "/")).lstrip("/")
    if norm.startswith("specs/cluster/"):
        return norm[len("specs/cluster/"):]
    return None


def _tpl_fill(node, element):
    """`node` with every `{{ .key }}` / `{{key}}` an ApplicationSet list element sets
    replaced by its value; other template expressions are left as written."""
    if isinstance(node, dict):
        return {k: _tpl_fill(v, element) for k, v in node.items()}
    if isinstance(node, list):
        return [_tpl_fill(v, element) for v in node]
    if isinstance(node, str) and "{{" in node:
        return _TEMPLATE_KEY_RE.sub(lambda m: str(element[m.group(1)])
                                    if m.group(1) in element else m.group(0), node)
    return node


def _argo_apps(doc, rel, report=True, root=None):
    """The Applications a document makes: itself, or one per list-generator element of
    an ApplicationSet (its template filled in). An ApplicationSet with any other
    generator over an in-tree chart cannot be expanded here: refused (n4)."""
    kind = doc.get("kind")
    if kind == "Application":
        yield doc
        return
    if kind != "ApplicationSet":
        return
    spec = doc.get("spec") if isinstance(doc.get("spec"), dict) else {}
    tmpl = spec.get("template") if isinstance(spec.get("template"), dict) else {}
    gens = spec.get("generators") or []
    if gens and all(isinstance(g, dict) and set(g) - {"selector"} == {"list"} for g in gens):
        for g in gens:
            for e in (g["list"].get("elements") or []):
                yield _tpl_fill(tmpl, e if isinstance(e, dict) else {})
        return
    for src in _argo_sources(tmpl):
        key = _argo_chart_key(src)
        if report and key is not None and root is not None \
                and os.path.isfile(os.path.join(root, key, "Chart.yaml")):
            fail("[image-pin]", "%s: ApplicationSet %r over this repo uses a generator other "
                 "than `list`, so the Applications (and helm values) it makes cannot be "
                 "expanded and rendered here" % (rel, (doc.get("metadata") or {}).get("name")))


def _helm_render_refs(root):
    """(refs-by-label, reason-not-run). Renders every in-tree chart with `helm template`:
    once with its own values, and once per Argo Application that points at it, with that
    Application's values / valuesObject / parameters, as Argo would."""
    if os.environ.get("HUGMESH_IMAGE_PIN_RENDER", "1") == "0":
        return None, "HUGMESH_IMAGE_PIN_RENDER=0"
    helm = shutil.which("helm")
    if not helm:
        return None, "helm not on PATH"
    charts = {}
    for dirpath, _dirnames, filenames in os.walk(root):
        if "Chart.yaml" in filenames and not _in_chart_templates(dirpath):
            charts[os.path.relpath(dirpath, root).replace(os.sep, "/")] = dirpath
    runs = [("%s (helm template, chart values)" % rel, d, "release", None, [], None)
            for rel, d in sorted(charts.items())]
    for path in _pin_files(root):
        rel = os.path.relpath(path, root)
        for app in (a for doc in _pin_docs(path, root) for a in _argo_apps(doc, rel, False)):
            for src in _argo_sources(app):
                spath = _argo_chart_key(src)
                if spath not in charts:
                    continue
                blk = src.get("helm") if isinstance(src.get("helm"), dict) else {}
                vals = {}
                if isinstance(blk.get("values"), str):
                    docs = _parse_embedded(blk["values"]) or []
                    if docs and isinstance(docs[0], dict):
                        vals = docs[0]
                elif isinstance(blk.get("values"), dict):
                    vals = blk["values"]
                vals = copy.deepcopy(vals)
                if isinstance(blk.get("valuesObject"), dict):
                    vals.update(copy.deepcopy(blk["valuesObject"]))
                sets = []
                for prm in blk.get("parameters") or []:
                    if isinstance(prm, dict) and isinstance(prm.get("name"), str) \
                            and not _helm_param_unsafe(prm["name"]):
                        flag = "--set-string" if prm.get("forceString") else "--set"
                        sets += [flag, "%s=%s" % (prm["name"], prm.get("value", ""))]
                # As Argo CD runs it: release = helm.releaseName or the Application's
                # name, --namespace = helm.namespace or the destination namespace.
                meta = app.get("metadata") if isinstance(app.get("metadata"), dict) else {}
                dest = (app.get("spec") or {}).get("destination") or {}
                release = str(blk.get("releaseName") or meta.get("name") or "release")
                ns = str(blk.get("namespace") or (dest.get("namespace") if isinstance(dest, dict)
                                                  else "") or "")
                runs.append(("%s (helm template via %s)" % (spath, rel), charts[spath],
                             release, vals, sets, ns or None))
    out = {}
    env = _offline_env()
    with tempfile.TemporaryDirectory() as tmp:
        for i, (label, d, release, vals, sets, ns) in enumerate(runs):
            cmd = [helm, "template", release, d]
            if ns:
                cmd += ["--namespace", ns]
            if vals is not None:
                vf = os.path.join(tmp, "values-%d.yaml" % i)
                with open(vf, "w", encoding="utf-8") as fh:
                    yaml.safe_dump(_strip_dup_keys(vals), fh)
                cmd += ["-f", vf]
            cmd += sets
            try:
                r = subprocess.run(cmd, capture_output=True, text=True, timeout=RENDER_TIMEOUT,
                                   env=env, stdin=subprocess.DEVNULL)
            except Exception as exc:
                _render_failure("helm template", label, exc)
                continue
            if r.returncode != 0:
                _render_failure("helm template", label, r.stderr)
                continue
            refs = []
            _WHERE[0] = label
            for doc in yaml.load_all(r.stdout, Loader=_AllPairsLoader):
                if isinstance(doc, (dict, list)):
                    refs.extend(_image_refs(doc, 1))
            out[label] = refs
    return out, None


def _strip_dup_keys(node):
    """A copy without the _DUP_KEYS bookkeeping key (it is not a value helm can read)."""
    if isinstance(node, dict):
        return {k: _strip_dup_keys(v) for k, v in node.items() if k != _DUP_KEYS}
    if isinstance(node, list):
        return [_strip_dup_keys(v) for v in node]
    return node


def check_image_pins(root):
    failed_before = len(failures)
    entries = 0
    third_party = 0
    stale = []
    used = set()
    entry_names = defaultdict(set)      # dir of a kustomize doc -> names its images: rewrite
    kdocs = []                          # (dir, rel, doc)
    entry_gap_refs = set()              # name:tag an IMAGE_DIGEST_KNOWN_GAPS entry renders
    # kustomize also loads a kustomization from an extensionless file named
    # `Kustomization`, which yaml_files() never yields: refuse it rather than not read it.
    for dirpath, _dirs, filenames in os.walk(root):
        if "Kustomization" in filenames:
            fail("[image-pin]", "%s: a kustomization in an extensionless `Kustomization` file "
                 "is not read by this gate; rename it kustomization.yaml"
                 % os.path.relpath(os.path.join(dirpath, "Kustomization"), root))
    for path in yaml_files(root):
        for doc in docs_of(path):
            if doc.get("kind") not in _KUSTOMIZE_KINDS:
                continue
            rel = os.path.relpath(path, root)
            d = os.path.dirname(path)
            kdocs.append((d, rel, doc))
            dname = os.path.relpath(d, root)
            for key in ("resources", "components", "bases"):
                for r in doc.get(key) or []:
                    # kustomize fetches ANY entry that is not a local file or directory
                    # as a remote (`git::github.com/..`, `github.com:org/repo//dir`, n16),
                    # so the test is "exists locally", not a list of remote spellings.
                    if not isinstance(r, str) or not os.path.exists(os.path.join(d, r)):
                        fail("[image-pin]", "%s: `%s:` pulls in the REMOTE %r: it is not a "
                             "file or directory in this checkout, so kustomize fetches it, "
                             "and the images it sets cannot be read here (and a branch "
                             "moves). Vendor it into the tree." % (rel, key, r))
            for key in _UNREADABLE_KUSTOMIZE_KEYS:
                if doc.get(key):
                    fail("[image-pin]", "%s: uses `%s:`, whose output (including any image it "
                         "sets) this check cannot read. Express it as resources, patches or "
                         "an `images:` entry." % (rel, key))
            imgs = doc.get("images") or []
            if not isinstance(imgs, list):
                fail("[image-pin]", "%s: `images:` is not a list" % rel)
                continue
            for e in imgs:
                if not isinstance(e, dict) or not e.get("name"):
                    fail("[image-pin]", "%s: an `images:` entry has no name: %r" % (rel, e))
                    continue
                entries += 1
                name = str(e["name"])
                entry_names[d].add(name)
                eff = str(e.get("newName") or name)
                raw_tag = e.get("newTag")
                digest = e.get("digest")
                where = "%s: image %s" % (rel, eff)
                if raw_tag is not None and not isinstance(raw_tag, str):
                    fail("[image-pin]",
                         "%s has newTag %r, which YAML read as a %s, not a string: quote it. "
                         "An unquoted 1.30 becomes 1.3 and pulls a different image from the "
                         "one written." % (where, raw_tag, type(raw_tag).__name__))
                    continue
                tag = (raw_tag or "").strip()
                if digest is not None and (not isinstance(digest, str)
                                           or not _DIGEST_RE.match(digest)
                                           or len(set(digest[7:])) < 2):
                    fail("[image-pin]",
                         "%s has digest %r, which is not sha256:<64 lowercase hex> (or is a "
                         "repeated-character placeholder); it pins nothing." % (where, digest))
                    continue
                if not tag and not digest:
                    fail("[image-pin]",
                         "%s has no newTag and no digest: an untagged image is an implicit "
                         ":latest." % where)
                    continue
                if tag.lower() == "latest":
                    fail("[image-pin]",
                         "%s is pinned to the mutable tag %r: the pod runs whatever the "
                         "publisher pushed last. Pin a release tag AND its digest." % (where, tag))
                    continue
                if _is_first_party(eff):
                    continue
                third_party += 1
                gap = "%s:%s:%s" % (dname, eff, tag)
                if not tag or _floating_tag(tag):
                    fail("[image-pin]",
                         "%s (third-party) has tag %r, which is not a version (e.g. 1.27-alpine, "
                         "v0.15.0): a floating name such as stable/main/edge moves under the "
                         "cluster." % (where, tag))
                elif digest:
                    if gap in IMAGE_DIGEST_KNOWN_GAPS:
                        stale.append(gap)
                elif gap in IMAGE_DIGEST_KNOWN_GAPS:
                    entry_gap_refs.add("%s:%s" % (eff, tag))
                else:
                    fail("[image-pin]",
                         "%s (third-party) is pinned by tag %r only: a tag is mutable, so the "
                         "registry can change what it names. Add `digest: sha256:<64 hex>` "
                         "(resolve it from the registry; kustomize renders name:tag@digest)."
                         % (where, tag))
    for gap in sorted(set(stale)):
        fail("[image-pin]",
             "IMAGE_DIGEST_KNOWN_GAPS lists %s but it now carries a digest: remove the entry so "
             "the allowlist cannot outlive the gap." % gap)
    for gap in sorted(IMAGE_DIGEST_KNOWN_GAPS):
        live = any(any(
            isinstance(e, dict) and isinstance(e.get("newTag"), str)
            and "%s:%s:%s" % (os.path.relpath(d, root), e.get("newName") or e.get("name"),
                              e["newTag"].strip()) == gap
            for e in doc.get("images") or []) for d, _rel, doc in kdocs)
        if not live:
            fail("[image-pin]",
                 "IMAGE_DIGEST_KNOWN_GAPS lists %s but no kustomization carries it: the entry "
                 "names nothing, remove or correct it." % gap)

    # Which names a kustomization directory rewrites (its own entries plus those of every
    # Component it includes), and which files a kustomization in ANOTHER directory pulls in
    # by path (the rewrite in the file's own directory does not apply there).
    rewrites = defaultdict(set)
    foreign_includers = defaultdict(list)   # abs file -> [dir of including kustomization]
    for d, rel, doc in kdocs:
        if doc.get("kind") != "Kustomization":
            continue
        rewrites[d] |= entry_names[d]
        for c in doc.get("components") or []:
            if isinstance(c, str):
                rewrites[d] |= entry_names[os.path.normpath(os.path.join(d, c))]
        for r in doc.get("resources") or []:
            if not isinstance(r, str):
                continue
            p = os.path.normpath(os.path.join(d, r))
            if os.path.isfile(p) and os.path.dirname(p) != d:
                foreign_includers[p].append(d)

    def exempt(name, own_dir, file_path):
        if name not in rewrites.get(own_dir, set()):
            return False
        return all(name in rewrites.get(k, set()) for k in foreign_includers.get(file_path, []))

    def judge_all(refs, where, own_dir, file_path, exemptible=True, rendered=False):
        n = 0
        for ref in refs:
            if not isinstance(ref, str):
                fail("[image-pin]", "%s: image %r is not a string" % (where, ref))
                continue
            if _is_placeholder_ref(ref):
                continue
            n += 1
            name, tag, _dg = _split_image_ref(ref.strip())
            # A literal :latest is refused even behind a rewrite: the tag is what a
            # reader of the file trusts, and the rewrite is one edit from vanishing.
            if exemptible and isinstance(ref, _ContainerRef) and tag.lower() != "latest" \
                    and exempt(name, own_dir, file_path):
                continue
            if rendered and ref.strip() in entry_gap_refs:
                continue  # the `images:` entry that renders it was judged by rule (d)
            why = _judge_ref(ref, used)
            if why:
                fail("[image-pin]", "%s: image %r %s." % (where, ref, why))
        return n

    # Patches and replacements of every Kustomization / Component.
    patched = 0
    for d, rel, doc in kdocs:
        _WHERE[0] = rel
        is_comp = doc.get("kind") == "Component"
        for obj in _patch_objects(doc, d, rel):
            # The images transformer runs after a Kustomization's own patches, so a
            # patched name its own `images:` rewrites is governed by that entry. A
            # Component's patches get no such credit.
            patched += judge_all(list(_patch_image_refs(obj, rel)), "%s (patch)" % rel,
                                 d, None, exemptible=not is_comp)
        _check_replacements(doc, d, rel)
        for label, text in _generator_texts(doc, d, rel):
            _WHERE[0] = "%s (%s)" % (rel, label)
            patched += judge_all(list(_image_refs(text, 1)), "%s (%s)" % (rel, label),
                                 d, None, exemptible=False)

    raw = 0
    pin_files = list(_pin_files(root))
    scanned = {os.path.abspath(p) for p in pin_files}
    root_abs = os.path.abspath(root)
    # A kustomization can list a resource file under any name (kustomize reads it as
    # YAML) or from outside this tree: read every such file too, or refuse it.
    extra = []                                  # (abs path, kustomization dir, rel)
    for d, rel, doc in kdocs:
        for key in ("resources", "components", "bases"):
            for r in doc.get(key) or []:
                if not isinstance(r, str) or "://" in r or "?ref=" in r:
                    continue
                p = os.path.abspath(os.path.join(d, r))
                inside = p == root_abs or p.startswith(root_abs + os.sep)
                if os.path.isfile(p):
                    if p not in scanned and key == "resources":
                        extra.append((p, d, rel))
                elif os.path.isdir(p) and not inside:
                    fail("[image-pin]", "%s: `%s:` pulls in %s, a directory outside the tree "
                         "this check reads; the images it sets cannot be checked. Move it "
                         "under specs/cluster." % (rel, key, r))
    for p, d, rel in extra:
        _WHERE[0] = "%s (resource %s)" % (rel, os.path.relpath(p, root))
        for doc in _resource_file_docs(p, rel):
            if isinstance(doc, dict) and doc.get("kind") in _KUSTOMIZE_KINDS:
                continue
            raw += judge_all(list(_image_refs(doc)), _WHERE[0], d, os.path.normpath(p))
    # A chart dependency is a chart this tree does not hold (n15): its templates and
    # default images are never read, and a version range moves.
    for dirpath, _dirs, filenames in os.walk(root):
        if "Chart.yaml" in filenames:
            crel = os.path.relpath(os.path.join(dirpath, "Chart.yaml"), root)
            for cdoc in docs_of(os.path.join(dirpath, "Chart.yaml")):
                if cdoc.get("dependencies"):
                    fail("[image-pin]", "%s: declares chart `dependencies:`, charts this check "
                         "never reads (their images and templates); vendor them as in-tree "
                         "charts or deploy them as their own Argo app" % crel)
            if os.path.isdir(os.path.join(dirpath, "charts")) and os.listdir(
                    os.path.join(dirpath, "charts")):
                fail("[image-pin]", "%s: has a charts/ subdirectory (vendored subcharts or "
                     "archives) that this check does not render" % crel)
    for rel, refs in _chart_template_refs(root, scanned):
        raw += judge_all(refs, "%s (chart file, read as text)" % rel, None, None,
                         exemptible=False)
    for path in pin_files:
        if os.path.basename(path) in ("kustomization.yaml", "kustomization.yml"):
            continue
        rel = os.path.relpath(path, root)
        d = os.path.dirname(path)
        _WHERE[0] = rel
        for doc in _pin_docs(path, root):
            if doc.get("kind") in _KUSTOMIZE_KINDS:
                continue
            raw += judge_all(list(_image_refs(doc)), rel, d, os.path.normpath(path))
            _check_argo_source_paths(doc, rel)
            _check_argo_source_fields(doc, rel, root)
            # An Argo Application's own kustomize overrides.
            for blk in _argo_kustomize_blocks(doc):
                for s in blk.get("images") or []:
                    new = str(s).split("=", 1)[-1]
                    raw += judge_all([new], "%s (kustomize.images override %r)" % (rel, s),
                                     d, None, exemptible=False)
                for obj in _patch_objects(blk, d, "%s (kustomize override)" % rel):
                    raw += judge_all(list(_patch_image_refs(obj, rel)),
                                     "%s (kustomize.patches override)" % rel, d, None,
                                     exemptible=False)
            # An Argo helm source's own parameters (applied on top of its values).
            for blk in _argo_helm_blocks(doc):
                raw += judge_all(_helm_override_refs(blk, rel),
                                 "%s (helm.parameters override)" % rel, d, None,
                                 exemptible=False)

    rendered, not_run = _render_refs(root)
    render_note = "render cross-check NOT run (%s)" % not_run
    if rendered is not None:
        n_ref = 0
        for d, refs in sorted(rendered.items()):
            n_ref += judge_all(refs, "%s (rendered by kubectl kustomize)"
                               % os.path.relpath(d, root), d, None, exemptible=False,
                               rendered=True)
        render_note = ("render cross-check ran: %d kustomization dir(s) rendered with kubectl, "
                       "%d rendered image ref(s) judged with no rewrite exemption"
                       % (len(rendered), n_ref))
    helm_rendered, helm_not_run = _helm_render_refs(root)
    if helm_rendered is None:
        render_note += "; helm render NOT run (%s)" % helm_not_run
    else:
        n_ref = 0
        for label, refs in sorted(helm_rendered.items()):
            n_ref += judge_all(refs, label, None, None, exemptible=False)
        render_note += ("; helm render ran: %d in-tree chart render(s) (chart values and every "
                        "Argo app pointing at a chart), %d rendered image ref(s) judged"
                        % (len(helm_rendered), n_ref))

    for key in sorted(set(RAW_DIGEST_KNOWN_GAPS) - used):
        fail("[image-pin]", "RAW_DIGEST_KNOWN_GAPS lists %s but no undigested ref relies on it "
             "any more: remove the entry so the ratchet cannot outlive the gap." % key)
    for key in sorted(set(FLOATING_TAG_KNOWN_GAPS) - used):
        fail("[image-pin]", "FLOATING_TAG_KNOWN_GAPS lists %s but no ref relies on it any "
             "more: remove the entry." % key)

    if not entries or not third_party or not raw:
        fail("[image-pin]",
             "vacuous: saw %d kustomize image entr(ies), %d third-party, %d workload image(s). "
             "The scan is not reading the tree (a key was renamed?), so it proved nothing."
             % (entries, third_party, raw))
    elif len(failures) == failed_before:
        ok("[image-pin]",
           "%d kustomize image entr(ies) (Kustomization + Component), %d workload/values "
           "image ref(s) and %d patch/generator image ref(s): none is :latest or untagged; no "
           "third-party ref carries a floating channel tag except %d recorded in "
           "FLOATING_TAG_KNOWN_GAPS; third-party refs carry a digest except %d version-tagged "
           "kustomize entr(ies) in IMAGE_DIGEST_KNOWN_GAPS and %d version-tagged ref(s) in "
           "RAW_DIGEST_KNOWN_GAPS (such a tag still moves on upstream patch releases); "
           "FIRST-PARTY images follow the moving `main` tag and are NOT checked beyond "
           ":latest/untagged; images a third-party (remote) helm chart defaults internally "
           "are not visible, and remote Argo helm sources are judged statically only; "
           "in-tree charts are read as text (a template that assembles a key or ref, or "
           "branches on render state, is refused) and rendered with helm when it is on "
           "PATH the way Argo CD renders them (release name, destination namespace, "
           "list ApplicationSets expanded); YAML under unknown tags is read as go-yaml "
           "reads it; a this-repo Argo source must track main; "
           "files read: .yaml/.yml/.json, kustomize resources of any name, ConfigMap "
           "binaryData / Secret data decoded, YAML !!binary decoded; %s"
           % (entries, raw, patched, len(FLOATING_TAG_KNOWN_GAPS),
              len(IMAGE_DIGEST_KNOWN_GAPS), len(RAW_DIGEST_KNOWN_GAPS), render_note))


# ── App-Store certificate template (service-catalog-ui#3) ────────────────────
# manifests/appstore-service-cert is not applied by anything here: the admin-BFF adds it
# as the second source of each App-Store service's Application and patches it
# (ApplicationOverlay.certPatches in hugmesh-admin-bff-api). These are the JSON pointers
# it replaces, per object; a template that loses one would make ArgoCD fail the patch.
APPSTORE_CERT_TEMPLATE_NAME = "appstore-service-cert"
APPSTORE_CERT_PLACEHOLDER_ROLE = "appstore-template-unpatched"
APPSTORE_CERT_PATCHED = {
    "VaultDynamicSecret": ["/metadata/name", "/spec/path", "/spec/parameters/common_name",
                           "/spec/parameters/alt_names", "/spec/parameters/ttl"],
    "ExternalSecret": ["/metadata/name", "/spec/target/name",
                       "/spec/dataFrom/0/sourceRef/generatorRef/name"],
}
# The flags the appstore-cert-roles policy must pin, and to what (its allowed_parameters).
APPSTORE_CERT_POLICY_PINS = {
    "allow_bare_domains": "true", "allow_subdomains": "false", "allow_glob_domains": "false",
    "allow_any_name": "false", "allow_localhost": "false", "allow_ip_sans": "false",
    "allow_wildcard_certificates": "false", "enforce_hostnames": "true",
}


def _pointer(doc, ptr):
    cur = doc
    for part in ptr.lstrip("/").split("/"):
        if isinstance(cur, list):
            if not part.isdigit() or int(part) >= len(cur):
                return False
            cur = cur[int(part)]
        elif isinstance(cur, dict):
            if part not in cur:
                return False
            cur = cur[part]
        else:
            return False
    return True


def check_appstore_cert_template(root):
    check = "[appstore-cert-template]"
    d = os.path.join(root, "manifests", "appstore-service-cert")
    kz = os.path.join(d, "kustomization.yaml")
    if not os.path.exists(kz):
        fail(check, "missing manifests/appstore-service-cert/kustomization.yaml (the template "
                    "the admin-BFF adds to App-Store Applications)")
        return
    try:
        resources = (yaml.safe_load(open(kz, encoding="utf-8")) or {}).get("resources") or []
        docs = []
        for r in resources:
            docs += [x for x in yaml.safe_load_all(open(os.path.join(d, r), encoding="utf-8"))
                     if isinstance(x, dict)]
    except Exception as exc:
        fail(check, "could not read the template: %s" % exc)
        return
    by_kind = {}
    for doc in docs:
        by_kind.setdefault(doc.get("kind"), []).append(doc)
    problems = []
    for kind, ptrs in APPSTORE_CERT_PATCHED.items():
        objs = by_kind.get(kind) or []
        if len(objs) != 1:
            problems.append("%d %s object(s), want exactly 1" % (len(objs), kind))
            continue
        obj = objs[0]
        meta = obj.get("metadata") or {}
        if meta.get("name") != APPSTORE_CERT_TEMPLATE_NAME:
            problems.append("%s is named %r; the admin-BFF's patches target %r"
                            % (kind, meta.get("name"), APPSTORE_CERT_TEMPLATE_NAME))
        if "namespace" in meta:
            problems.append("%s sets a namespace; the service's Application destination "
                            "must decide it" % kind)
        for ptr in ptrs:
            if not _pointer(obj, ptr):
                problems.append("%s has no %s, which the admin-BFF replaces" % (kind, ptr))
    vds = (by_kind.get("VaultDynamicSecret") or [{}])[0]
    spec = vds.get("spec") or {}
    if spec.get("path") != "pki_int/issue/" + APPSTORE_CERT_PLACEHOLDER_ROLE:
        problems.append("the unpatched issue path is %r, not the placeholder "
                        "pki_int/issue/%s that no role answers"
                        % (spec.get("path"), APPSTORE_CERT_PLACEHOLDER_ROLE))
    params = spec.get("parameters") or {}
    for key in ("common_name", "alt_names"):
        if not str(params.get(key, "")).endswith(".invalid"):
            problems.append("the unpatched %s %r is not under .invalid" % (key, params.get(key)))
    es = (by_kind.get("ExternalSecret") or [{}])[0]
    gref = (((es.get("spec") or {}).get("dataFrom") or [{}])[0].get("sourceRef") or {}).get("generatorRef") or {}
    if gref.get("name") != APPSTORE_CERT_TEMPLATE_NAME or gref.get("kind") != "VaultDynamicSecret":
        problems.append("the ExternalSecret does not read the template's VaultDynamicSecret")

    # the placeholder must never be a real role, and the template must never be applied as-is.
    cm = os.path.join(root, "manifests", "vault-pki", "pki-init-configmap.yaml")
    try:
        script = yaml.safe_load(open(cm, encoding="utf-8"))["data"]["init-pki.sh"]
    except Exception as exc:
        fail(check, "could not read init-pki.sh: %s" % exc)
        return
    if "roles/" + APPSTORE_CERT_PLACEHOLDER_ROLE in script:
        problems.append("vault-pki-init creates the placeholder role %s, so an unpatched "
                        "template would mint" % APPSTORE_CERT_PLACEHOLDER_ROLE)
    for app in sorted(glob.glob(os.path.join(root, "apps", "*.yaml"))):
        if "manifests/appstore-service-cert" in open(app, encoding="utf-8").read():
            problems.append("%s applies the template directly; it is only ever a patched "
                            "second source" % os.path.relpath(app, root))

    # the policy the admin-BFF's token carries: appstore-* roles only, wideners pinned.
    m = re.search(r'vault policy write appstore-cert-roles - <<POLICY\n(.*?)\n\s*POLICY\n', script, re.S)
    if not m:
        problems.append("init-pki.sh writes no appstore-cert-roles policy")
    else:
        body = m.group(1)
        paths = re.findall(r'path\s+"([^"]+)"', body)
        if paths != ["${PKI}/roles/appstore-*"]:
            problems.append("appstore-cert-roles grants %r; it must grant exactly "
                            "${PKI}/roles/appstore-*" % paths)
        if "allowed_parameters" not in body:
            problems.append("appstore-cert-roles has no allowed_parameters")
        for flag, want in APPSTORE_CERT_POLICY_PINS.items():
            fm = re.search(r'"%s"\s*=\s*\[\s*([a-z]+)\s*\]' % re.escape(flag), body)
            if not fm or fm.group(1) != want:
                problems.append("appstore-cert-roles does not pin %s to [%s]" % (flag, want))
    if problems:
        for p_ in problems:
            fail(check, p_)
        return
    ok(check, "the App-Store certificate template carries every field the admin-BFF patches "
              "(%d), mints nothing unpatched, is applied by no Application, and the "
              "appstore-cert-roles policy grants only ${PKI}/roles/appstore-* with %d widening "
              "flags pinned" % (sum(len(v) for v in APPSTORE_CERT_PATCHED.values()),
                                len(APPSTORE_CERT_POLICY_PINS)))


def check_app_source_owner(root):
    """No two Applications may render the same manifests/ directory.

    apps/49e-home-ui.yaml was written as a copy of the Home Assistant one and kept
    its `path: specs/cluster/manifests/home`. Both Applications then owned Home
    Assistant and fought over it, and nothing deployed manifests/home-ui: the gateway
    route to the UI answered 503 while every manifest on its own was valid.
    """
    owners = defaultdict(set)
    for path in sorted(glob.glob(os.path.join(root, "apps", "*.yaml"))):
        for doc in docs_of(path):
            if not isinstance(doc, dict) or doc.get("kind") != "Application":
                continue
            spec = doc.get("spec") or {}
            sources = spec.get("sources") or [spec.get("source") or {}]
            for source in sources:
                where = (source.get("path") or "").strip("/")
                if "/manifests/" in where:
                    owners[where].add("%s (%s)" % ((doc.get("metadata") or {}).get("name"),
                                                   os.path.basename(path)))
    shared = {w: o for w, o in owners.items() if len(o) > 1}
    for where, names in sorted(shared.items()):
        fail("[app-source-owner]",
             "%s is rendered by %d Applications: %s. They overwrite each other, and the "
             "directory one of them was meant to deploy is deployed by nobody."
             % (where, len(names), ", ".join(sorted(names))))
    if len(owners) < 20:
        fail("[app-source-owner]",
             "only %d Application source paths found; the scan is not reading apps/" % len(owners))
    elif not shared:
        ok("[app-source-owner]",
           "%d manifests directories are each deployed by one Application" % len(owners))


def check_initdb_exit(root):
    """An initdb script may not end with a plain `exit 0`.

    The postgres image SOURCES a script that is not executable, and a ConfigMap mounts it
    without the bit. `exit 0` in 90-citus.sh therefore ended the entrypoint itself: ten
    databases stopped in the middle of their first start and only ran after a restart.
    """
    scripts = sorted(glob.glob(os.path.join(root, "manifests", "*", "initdb", "*.sh")))
    bad = [os.path.relpath(p, root) for p in scripts
           if re.search(r"^(?!\s*#)(?!.*\breturn 0\b).*\bexit 0\b", text_of(p), re.M)]
    for path in bad:
        fail("[initdb-exit]",
             "%s runs `exit 0`, which stops the database container during its first start. "
             "Write `return 0 2>/dev/null || exit 0`." % path)
    if len(scripts) < 10:
        fail("[initdb-exit]", "only %d initdb scripts found; the scan is not reading them" % len(scripts))
    elif not bad:
        ok("[initdb-exit]", "%d initdb scripts leave the postgres entrypoint running" % len(scripts))


# Pages the host shell serves itself, signed in or not. The gateway sends a person it
# refuses to /home?denied=<path>.
SHELL_PUBLIC_PAGES = ("/home", "/about")


def check_shell_public_pages(root):
    """No remote or role floor may sit on a page the host shell serves to everyone.

    The Home and building UI was first mounted at /home. A role floor there refuses
    the page people are sent to WHEN they are refused, so everybody without the role
    gets a redirect loop instead of the denied notice.
    """
    def on_shell_page(pattern):
        return any(pattern == page or pattern.startswith(page + "/")
                   for page in SHELL_PUBLIC_PAGES)

    routes = 0
    for doc in docs_of(os.path.join(root, "apps", "20-gateway-fe.yaml")):
        values = (((doc.get("spec") or {}).get("source") or {}).get("helm") or {})
        for uri, path in re.findall(r"uri:\s*(\S+)\s*\n\s*path:\s*(\S+)", values.get("values") or ""):
            routes += 1
            if "hugmesh-host-shell" in uri:
                continue
            for pattern in path.split(","):
                if on_shell_page(pattern):
                    fail("[shell-public-page]",
                         "apps/20-gateway-fe.yaml routes %s to %s, but the host shell serves "
                         "that page itself. Mount the remote on its own prefix." % (pattern, uri))
    rows = re.findall(r"\('hugmesh-fe-gateway',\s*'([^']+)',\s*'([^']+)'",
                      text_of(os.path.join(root, "manifests/route-access/initdb/20-schema.sql")))
    for pattern, role in rows:
        if on_shell_page(pattern) and role != "PUBLIC":
            fail("[shell-public-page]",
                 "20-schema.sql puts %s on %s, the host shell's public page: a refused person "
                 "is sent to /home, is refused again and loops." % (role, pattern))
    if routes < 20 or len(rows) < 60:
        fail("[shell-public-page]",
             "read only %d fe-gateway routes and %d seed rows; the scan is not reading them"
             % (routes, len(rows)))
    elif not any(c == "[shell-public-page]" for c, _ in failures):
        ok("[shell-public-page]",
           "%d fe-gateway routes and %d role floors leave %s to the host shell"
           % (routes, len(rows), " and ".join(SHELL_PUBLIC_PAGES)))


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    root = sys.argv[1]
    if not os.path.isdir(root):
        print("no such tree: %s" % root)
        return 2
    check_yaml(root)
    check_namespaces(root)
    check_route_services(root)
    check_gateway_relay_host(root)
    check_route_access(root)
    check_route_access_no_bare_wildcard(root)
    check_pki_roles(root)
    check_mtls_secrets(root)
    check_secret_key_refs(root)
    check_mcs(root)
    check_db_isolation(root)
    check_internal_surfaces(root)
    check_embedded_json(root)
    check_velero_backups(root)
    check_hpa_replicas(root)
    check_games_origin(root)
    check_federation_remotes(root)
    check_remote_strip_prefix(root)
    check_remote_route_targets(root)
    check_build_template_secrets(root)
    check_mcs_documented(root)
    check_gateway_netpol(root)
    check_workload_service_accounts(root)
    check_image_pins(root)
    check_appstore_cert_template(root)
    check_app_source_owner(root)
    check_shell_public_pages(root)
    check_initdb_exit(root)
    for check, msg in notes:
        print("  PASS %-24s %s" % (check, msg))
    for check, msg in failures:
        print("  FAIL %-24s %s" % (check, msg))
    print()
    print("== %d checks passed, %d findings ==" % (len(notes), len(failures)))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
