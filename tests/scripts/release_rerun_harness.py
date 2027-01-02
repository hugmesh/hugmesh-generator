#!/usr/bin/env python3
"""release_rerun_harness.py: run a release workflow offline, fail a signing step,
run it again, and check what got released (hugmesh-generator#861).

Why it exists. A release workflow pushes the image tags first and signs the pushed
digest afterwards. If a signing step fails, the tags already point at an unsigned
digest. What the next run does then decides whether a GitHub Release (or :latest)
can end up naming an unsigned image:

  - the wiki-ui shape before the repair: a workflow_dispatch on the tag skipped the
    build, every signing step was gated on the build having run, so they all
    skipped, and github-release created a Release over the unsigned digest;
  - the repaired shape (hugmesh-forum-api#8): the overwrite guard hands the
    published digest of THIS commit to the signing steps, so the re-run signs it.

Grepping the workflow for the right `if:` strings cannot show that the jobs, run in
order with GitHub's step and job rules, end in a signed release. This harness runs
them. It reads the workflow file, evaluates every `if:` the way GitHub does (a
condition without a status function gets an implicit `success() &&`), runs every
`run:` body in bash with stand-ins for docker, cosign and gh on PATH, and stands in
for the `uses:` actions (build-push, attestations, SBOM) itself. All of them read
and write one fake registry, so a step that signs a digest, a step that checks which
digest a tag resolves to, and `gh release create` all see the same state.

What is NOT simulated (it is the subject of other suites): the version job, whose
outputs a scenario gives directly, and the release-channel script, which a stand-in
replaces with the tag list the scenario names (scripts/test-mesh-node-release-
channel.sh tests the real one). The harness knows only the actions listed in
ACTIONS; a workflow that uses another one is refused rather than guessed at.

Usage:
  release_rerun_harness.py --self-test
  release_rerun_harness.py --workflow PATH --image ghcr.io/hugmesh/NAME
      --tag-prefix PREFIX [--expect repair|refuse] [--only SCENARIO]

Exit 0 when every scenario holds, 1 when one does not, 2 when the harness itself
could not run the workflow (an unknown action, an expression it cannot read).
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap

try:
    import yaml
except ImportError:  # pragma: no cover - the CI legs install PyYAML
    print("FATAL: PyYAML is not installed; this harness cannot read a workflow")
    sys.exit(2)


class HarnessError(Exception):
    """The harness could not run the workflow as written (not a finding)."""


# ── the fake world: one registry, its signatures, the GitHub Releases ─────────
#
# state.json:
#   tags:      {"ghcr.io/hugmesh/x:0.5.0": "sha256:..."}
#   manifests: {"sha256:...": "<raw manifest text>"}
#   signed:    {"sha256:...": ["cosign", "provenance", "sbom"]}
#   releases:  {"v0.5.0": {"args": [...], "tags": {...}, "signed": {...}}}
#   fail:      ["cosign"]  (steps that fail in this run; consumed per run)
#   injected:  ["cosign"]  (failures that actually fired)
#   log:       [...]

STUB_DOCKER = r'''#!/usr/bin/env python3
import json, os, sys
state_path = os.environ["HARNESS_STATE"]
st = json.load(open(state_path))
a = sys.argv[1:]
def save():
    json.dump(st, open(state_path, "w"), indent=1)
if a[:3] == ["buildx", "imagetools", "inspect"] and len(a) >= 4:
    ref = a[3]
    rest = a[4:]
    raw = "--raw" in rest
    fmt = None
    if "--format" in rest:
        i = rest.index("--format")
        fmt = rest[i + 1] if i + 1 < len(rest) else ""
        rest = rest[:i] + rest[i + 2:]
        if fmt not in ("{{json .Manifest.Digest}}", "{{.Manifest.Digest}}"):
            sys.stderr.write("harness docker stand-in: unsupported --format %r\n" % fmt)
            sys.exit(2)
    other = [x for x in rest if x != "--raw"]
    if other:
        sys.stderr.write("harness docker stand-in: unsupported flags %r\n" % other)
        sys.exit(2)
    if "@" in ref:
        digest = ref.split("@", 1)[1]
        found = digest in st["manifests"]
    else:
        digest = st["tags"].get(ref)
        found = digest is not None
    st["log"].append("docker inspect %s -> %s" % (ref, digest if found else "not found"))
    save()
    if not found:
        sys.stderr.write("ERROR: %s: not found\n" % ref)
        sys.exit(1)
    body = st["manifests"][digest]
    if fmt is not None:
        sys.stdout.write((json.dumps(digest) if fmt.startswith("{{json") else digest) + "\n")
    elif raw:
        sys.stdout.write(body)  # exact bytes: sha256sum of this is the digest
    else:
        sys.stdout.write("Name:      %s\nMediaType: application/vnd.oci.image.index.v1+json\nDigest:    %s\n" % (ref, digest))
    sys.exit(0)
if a[:3] == ["buildx", "imagetools", "create"]:
    # A multi-arch index over per-arch digests pushed earlier: a new digest under
    # every -t tag (what a build-push-action push does for a one-job workflow).
    rest, tags, srcs, i = a[3:], [], [], 0
    while i < len(rest):
        if rest[i] in ("-t", "--tag"):
            tags.append(rest[i + 1]); i += 2
        elif rest[i] == "--annotation":
            i += 2
        elif rest[i].startswith("-"):
            sys.stderr.write("harness docker stand-in: unsupported flag %r\n" % rest[i]); sys.exit(2)
        else:
            srcs.append(rest[i]); i += 1
    if not tags or not srcs:
        sys.stderr.write("harness docker stand-in: imagetools create needs -t and sources\n"); sys.exit(1)
    for src in srcs:
        d = src.split("@", 1)[1] if "@" in src else st["tags"].get(src)
        if d not in st["manifests"]:
            sys.stderr.write("ERROR: %s: not found\n" % src); sys.exit(1)
    if "push" in st["fail"]:
        st["injected"].append("push"); save(); sys.exit(1)
    import hashlib
    st["builds"] += 1
    raw = json.dumps({"schemaVersion": 2, "build": st["builds"], "index": srcs}, sort_keys=True)
    digest = "sha256:" + hashlib.sha256(raw.encode()).hexdigest()
    st["manifests"][digest] = raw
    for t in tags:
        st["tags"][t] = digest
    st["log"].append("imagetools create %s -> %s" % (",".join(tags), digest))
    save()
    sys.exit(0)
sys.stderr.write("harness docker stand-in: unsupported command %r\n" % (a,))
sys.exit(2)
'''

STUB_COSIGN = r'''#!/usr/bin/env python3
import json, os, re, sys
state_path = os.environ["HARNESS_STATE"]
st = json.load(open(state_path))
a = sys.argv[1:]
def save():
    json.dump(st, open(state_path, "w"), indent=1)
if a and a[0] == "sign":
    refs = [x for x in a[1:] if not x.startswith("-")]
    if len(refs) != 1:
        sys.stderr.write("harness cosign stand-in: expected one image ref, got %r\n" % refs)
        sys.exit(2)
    ref = refs[0]
    if "cosign" in st["fail"]:
        st["injected"].append("cosign")
        st["log"].append("cosign sign %s -> injected failure" % ref)
        save()
        sys.stderr.write("Error: signing %s: injected failure (harness)\n" % ref)
        sys.exit(1)
    m = re.fullmatch(r"(ghcr\.io/[a-z0-9._/-]+)@(sha256:[0-9a-f]{64})", ref)
    if not m:
        sys.stderr.write("harness cosign stand-in: %r is not repo@sha256:<64 hex>\n" % ref)
        sys.exit(1)
    digest = m.group(2)
    if digest not in st["manifests"]:
        sys.stderr.write("Error: %s: MANIFEST_UNKNOWN\n" % ref)
        sys.exit(1)
    st["signed"].setdefault(digest, [])
    st["signed"][digest].append("cosign")
    st["signed_by_run"].setdefault(str(st["run"]), []).append(digest)
    st["log"].append("cosign sign %s" % ref)
    save()
    sys.exit(0)
sys.stderr.write("harness cosign stand-in: unsupported command %r\n" % (a,))
sys.exit(2)
'''

STUB_GH = r'''#!/usr/bin/env python3
import json, os, sys
state_path = os.environ["HARNESS_STATE"]
st = json.load(open(state_path))
a = sys.argv[1:]
def save():
    json.dump(st, open(state_path, "w"), indent=1)
if a[:2] == ["release", "view"] and len(a) >= 3:
    sys.exit(0 if a[2] in st["releases"] else 1)
if a[:2] == ["release", "create"] and len(a) >= 3:
    tag = a[2]
    if tag in st["releases"]:
        sys.stderr.write("a release with the same tag name already exists: %s\n" % tag)
        sys.exit(1)
    # Snapshot what the release names at the moment it is created.
    st["releases"][tag] = {
        "args": a[3:], "run": st["run"],
        "tags": dict(st["tags"]),
        "signed": {d: list(k) for d, k in st["signed"].items()},
    }
    st["log"].append("gh release create %s" % tag)
    save()
    sys.exit(0)
sys.stderr.write("harness gh stand-in: unsupported command %r\n" % (a,))
sys.exit(2)
'''

STUB_CHANNEL = r'''#!/usr/bin/env bash
# harness stand-in for the release-channel script: the scenario's tag list.
set -eu
cat "$HARNESS_CHANNEL_OUT"
'''

STUB_GIT = r'''#!/usr/bin/env bash
# harness stand-in for git: the checkout is this run's commit, and nothing else is
# reachable (a fetch or any other command fails, so a step that needs one fails).
case "$*" in
  "rev-parse HEAD") echo "$GITHUB_SHA"; exit 0 ;;
  "rev-parse --short=12 HEAD") echo "${GITHUB_SHA:0:12}"; exit 0 ;;
esac
echo "harness git stand-in: unsupported command: git $*" >&2
exit 2
'''

STUB_SMOKE = '''#!/usr/bin/env bash
# harness stand-in for the image boot test
exit 0
'''


def load_state(path):
    with open(path) as f:
        return json.load(f)


def save_state(path, st):
    with open(path, "w") as f:
        json.dump(st, f, indent=1)


# ── GitHub expressions ────────────────────────────────────────────────────────

TOKEN = re.compile(r"""
    \s*(?:
      (?P<str>'(?:[^']|'')*')
     |(?P<num>-?\d+(?:\.\d+)?)
     |(?P<op>==|!=|&&|\|\||<=|>=|<|>|!|\(|\)|,|\[|\])
     |(?P<id>[A-Za-z_][A-Za-z0-9_-]*(?:\.[A-Za-z_*][A-Za-z0-9_-]*)*)
    )""", re.X)

STATUS_FUNCS = ("success", "failure", "always", "cancelled")


def tokenize(expr):
    out, pos = [], 0
    expr = expr.strip()
    while pos < len(expr):
        m = TOKEN.match(expr, pos)
        if not m or m.end() == pos:
            raise HarnessError("cannot read expression %r at %r" % (expr, expr[pos:]))
        pos = m.end()
        for kind in ("str", "num", "op", "id"):
            if m.group(kind) is not None:
                out.append((kind, m.group(kind)))
                break
        if expr[pos:].strip() == "":
            break
    return out


def to_str(v):
    if v is None:
        return ""
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, float) and v.is_integer():
        return str(int(v))
    return str(v)


def truthy(v):
    if v is None or v is False:
        return False
    if isinstance(v, (int, float)) and not isinstance(v, bool):
        return v != 0
    if isinstance(v, str):
        return v != ""
    return True


def to_num(v):
    if v is None or v is False or v == "":
        return 0.0
    if v is True:
        return 1.0
    if isinstance(v, (int, float)):
        return float(v)
    try:
        return float(v)
    except ValueError:
        return float("nan")


def loose_eq(a, b):
    """GitHub's ==: strings compare case-insensitively; mixed types go to numbers."""
    if isinstance(a, str) and isinstance(b, str):
        return a.casefold() == b.casefold()
    if type(a) is type(b):
        return a == b
    return to_num(a) == to_num(b)


class Expr:
    def __init__(self, expr, ctx):
        self.toks = tokenize(expr)
        self.i = 0
        self.ctx = ctx
        self.expr = expr

    def peek(self):
        return self.toks[self.i] if self.i < len(self.toks) else (None, None)

    def take(self, val=None):
        tok = self.peek()
        if val is not None and tok[1] != val:
            raise HarnessError("expected %r in %r" % (val, self.expr))
        self.i += 1
        return tok

    def parse(self):
        v = self.or_()
        if self.i != len(self.toks):
            raise HarnessError("trailing tokens in %r" % self.expr)
        return v

    def or_(self):
        v = self.and_()
        while self.peek()[1] == "||":
            self.take()
            r = self.and_()
            v = v if truthy(v) else r
        return v

    def and_(self):
        v = self.cmp()
        while self.peek()[1] == "&&":
            self.take()
            r = self.cmp()
            v = r if truthy(v) else v
        return v

    def cmp(self):
        v = self.unary()
        while self.peek()[1] in ("==", "!=", "<", ">", "<=", ">="):
            op = self.take()[1]
            r = self.unary()
            if op == "==":
                v = loose_eq(v, r)
            elif op == "!=":
                v = not loose_eq(v, r)
            else:
                a, b = to_num(v), to_num(r)
                v = {"<": a < b, ">": a > b, "<=": a <= b, ">=": a >= b}[op]
        return v

    def unary(self):
        if self.peek()[1] == "!":
            self.take()
            return not truthy(self.unary())
        return self.primary()

    def primary(self):
        kind, val = self.take()
        if kind == "str":
            return val[1:-1].replace("''", "'")
        if kind == "num":
            return float(val)
        if val == "(":
            v = self.or_()
            self.take(")")
            return v
        if kind == "id":
            if val in ("true", "false"):
                return val == "true"
            if val == "null":
                return None
            if self.peek()[1] == "(":
                self.take("(")
                args = []
                if self.peek()[1] != ")":
                    args.append(self.or_())
                    while self.peek()[1] == ",":
                        self.take()
                        args.append(self.or_())
                self.take(")")
                return self.call(val, args)
            v = self.lookup(val)
            while self.peek()[1] == "[":
                self.take("[")
                key = self.or_()
                self.take("]")
                v = v.get(to_str(key)) if isinstance(v, dict) else None
            return v
        raise HarnessError("unexpected %r in %r" % (val, self.expr))

    def lookup(self, path):
        parts = path.split(".")
        root = parts[0]
        if root not in self.ctx:
            raise HarnessError("unknown context %r in %r" % (root, self.expr))
        v = self.ctx[root]
        for p in parts[1:]:
            v = v.get(p) if isinstance(v, dict) else None
        return v

    def call(self, name, args):
        n = name.lower()
        if n in STATUS_FUNCS:
            return self.ctx["__status__"](n)
        if n == "startswith":
            return to_str(args[0]).casefold().startswith(to_str(args[1]).casefold())
        if n == "endswith":
            return to_str(args[0]).casefold().endswith(to_str(args[1]).casefold())
        if n == "contains":
            hay = args[0]
            if isinstance(hay, list):
                return any(loose_eq(x, args[1]) for x in hay)
            return to_str(args[1]).casefold() in to_str(hay).casefold()
        if n == "format":
            fmt = to_str(args[0])
            return re.sub(r"\{(\d+)\}", lambda m: to_str(args[1 + int(m.group(1))]), fmt)
        if n == "hashfiles":
            # No file tree is checked out; a fixed hash keeps cache keys readable.
            return hashlib.sha256(("|".join(to_str(a) for a in args)).encode()).hexdigest()
        if n == "tojson":
            return json.dumps(args[0])
        raise HarnessError("function %s() is not supported by the harness" % name)


def strip_wrapper(cond):
    cond = cond.strip()
    m = re.fullmatch(r"\$\{\{(.*)\}\}", cond, re.S)
    return m.group(1).strip() if m else cond


def eval_if(cond, ctx):
    """GitHub's rule: an `if:` with no status function is `success() && (cond)`."""
    if cond is None:
        return truthy(Expr("success()", ctx).parse())
    if isinstance(cond, bool):
        cond = "true" if cond else "false"
    expr = strip_wrapper(str(cond))
    if not re.search(r"\b(%s)\s*\(" % "|".join(STATUS_FUNCS), expr, re.I):
        expr = "success() && (%s)" % expr
    return truthy(Expr(expr, ctx).parse())


def interp(value, ctx):
    if value is None:
        return ""
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return to_str(value)
    return re.sub(r"\$\{\{(.*?)\}\}", lambda m: to_str(Expr(m.group(1), ctx).parse()), str(value), flags=re.S)


def parse_kv_file(path):
    """GITHUB_OUTPUT / GITHUB_ENV: key=value lines and key<<DELIM heredocs."""
    out = {}
    if not os.path.exists(path):
        return out
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    i = 0
    while i < len(lines):
        line = lines[i]
        m = re.match(r"^([A-Za-z0-9_.-]+)<<(.+)$", line)
        if m:
            key, delim, buf = m.group(1), m.group(2), []
            i += 1
            while i < len(lines) and lines[i] != delim:
                buf.append(lines[i])
                i += 1
            if i >= len(lines):
                raise HarnessError("unterminated %s<<%s in %s" % (key, delim, os.path.basename(path)))
            out[key] = "\n".join(buf)
        elif "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
        i += 1
    return out


# ── the runner ────────────────────────────────────────────────────────────────

class Run:
    """One workflow run (or one "Re-run failed jobs" attempt of it)."""

    MATRIX = {}   # --matrix: the one leg of the image job's matrix this run plays

    def __init__(self, world, wf, github, stub_jobs, prior=None, stub_steps=()):
        self.world = world
        self.stub_steps = set(stub_steps)   # step names treated as green, not run
        self.wf = wf
        self.github = github
        self.stub_jobs = stub_jobs          # {job id: outputs} not executed
        self.prior = prior                  # previous attempt's job results
        self.jobs = {}                      # {job id: {"result", "outputs"}}
        self.trace = []

    def ctx(self, job_env, steps, needs, status):
        return {
            "github": self.github,
            "env": job_env,
            "secrets": {"GITHUB_TOKEN": "harness-token", "SITE_DISPATCH_TOKEN": ""},
            "runner": {"temp": self.world.runner_temp, "os": "Linux", "arch": "X64"},
            "steps": steps,
            "needs": needs,
            "matrix": dict(self.MATRIX),
            "vars": {},
            "inputs": {},
            "job": {"status": "success"},
            "__status__": status,
        }

    def order(self):
        jobs = self.wf["jobs"]
        done, out = set(), []

        def visit(j, stack=()):
            if j in done:
                return
            if j in stack:
                raise HarnessError("job cycle through %s" % j)
            need = jobs[j].get("needs") or []
            if isinstance(need, str):
                need = [need]
            for n in need:
                if n not in jobs:
                    raise HarnessError("job %s needs unknown job %s" % (j, n))
                visit(n, stack + (j,))
            done.add(j)
            out.append(j)

        for j in jobs:
            visit(j)
        return out

    def run(self):
        for jid in self.order():
            job = self.wf["jobs"][jid]
            need = job.get("needs") or []
            if isinstance(need, str):
                need = [need]
            needs = {n: self.jobs[n] for n in need}
            if self.prior and self.prior[jid]["result"] == "success":
                # "Re-run failed jobs" keeps a successful job's result and outputs.
                self.jobs[jid] = self.prior[jid]
                self.trace.append("%s: kept from the previous attempt" % jid)
                continue
            if jid in self.stub_jobs:
                self.jobs[jid] = {"result": "success", "outputs": dict(self.stub_jobs[jid])}
                self.trace.append("%s: outputs given by the scenario" % jid)
                continue

            def job_status(fn, needs=needs):
                results = [n["result"] for n in needs.values()]
                if fn == "always":
                    return True
                if fn == "cancelled":
                    return False
                if fn == "failure":
                    return any(r == "failure" for r in results)
                return all(r == "success" for r in results)

            wf_env = {k: interp(v, self.ctx({}, {}, needs, job_status)) for k, v in (self.wf.get("env") or {}).items()}
            if not eval_if(job.get("if"), self.ctx(wf_env, {}, needs, job_status)):
                self.jobs[jid] = {"result": "skipped", "outputs": {}}
                self.trace.append("%s: skipped" % jid)
                continue
            self.jobs[jid] = self.run_job(jid, job, needs, wf_env)
            self.trace.append("%s: %s" % (jid, self.jobs[jid]["result"]))
        return self

    def run_job(self, jid, job, needs, wf_env):
        steps = {}
        failed = [False]

        def step_status(fn):
            if fn == "always":
                return True
            if fn == "cancelled":
                return False
            if fn == "failure":
                return failed[0]
            return not failed[0]

        env = dict(wf_env)
        for k, v in (job.get("env") or {}).items():
            env[k] = interp(v, self.ctx(env, steps, needs, step_status))
        for idx, step in enumerate(job.get("steps") or []):
            sid = step.get("id") or "__step%d" % idx
            name = step.get("name") or step.get("uses") or step.get("run", "")[:40]
            c = self.ctx(env, steps, needs, step_status)
            if not eval_if(step.get("if"), c):
                steps[sid] = {"outcome": "skipped", "conclusion": "skipped", "outputs": {}}
                self.trace.append("  %s/%s: skipped" % (jid, name))
                continue
            if name in self.stub_steps:
                check_stubbable(jid, step, name)
                STUBBED_SEEN.add(name)
                steps[sid] = {"outcome": "success", "conclusion": "success", "outputs": {}}
                self.trace.append("  %s/%s: success (stubbed, not run)" % (jid, name))
                continue
            senv = dict(env)
            for k, v in (step.get("env") or {}).items():
                senv[k] = interp(v, c)
            if "uses" in step:
                ok, outputs = self.world.action(step["uses"], {k: interp(v, c) for k, v in (step.get("with") or {}).items()}, name)
            else:
                ok, outputs, newenv = self.world.shell(step, senv, self.github, c)
                env.update(newenv)
            outcome = "success" if ok else "failure"
            conclusion = outcome
            if not ok and interp(step.get("continue-on-error", False), c).strip().lower() == "true":
                conclusion = "success"
            steps[sid] = {"outcome": outcome, "conclusion": conclusion, "outputs": outputs}
            self.trace.append("  %s/%s: %s" % (jid, name, outcome))
            if conclusion == "failure":
                failed[0] = True
        outputs = {}
        c = self.ctx(env, steps, needs, step_status)
        for k, v in (job.get("outputs") or {}).items():
            outputs[k] = interp(v, c)
        return {"result": "failure" if failed[0] else "success", "outputs": outputs}


STUBBED_SEEN = set()

# A stubbed step must be one that the signing path does not depend on. These words
# in a step's `run:` (or these actions) mark it as part of that path.
SIGNING_PATH = re.compile(r"cosign|imagetools|sha256sum|gh\s+release|attest")
# ... and a step that writes outputs or env for later steps is not a mere check.
WRITES_STATE = re.compile(r">>?\s*\"?\$\{?(GITHUB_OUTPUT|GITHUB_ENV)\b")
SIGNING_ACTIONS = ("docker/build-push-action", "sigstore/cosign-installer", "actions/attest-build-provenance",
                   "anchore/sbom-action", "actions/attest-sbom")


def check_stubbable(jid, step, name):
    uses = (step.get("uses") or "").split("@", 1)[0]
    if uses in SIGNING_ACTIONS or SIGNING_PATH.search(step.get("run") or "") \
            or WRITES_STATE.search(step.get("run") or "") or step.get("id"):
        raise HarnessError("step %s/%r is part of the push/sign path (or sets outputs) and cannot be stubbed" % (jid, name))


ACTIONS = {
    "actions/checkout", "docker/setup-qemu-action", "docker/setup-buildx-action",
    "docker/login-action", "docker/build-push-action", "sigstore/cosign-installer",
    "actions/attest-build-provenance", "anchore/sbom-action", "actions/attest-sbom",
    "actions/upload-artifact", "actions/download-artifact",
}


class World:
    ARTIFACTS = []   # --artifact: files a download-artifact step writes

    def __init__(self, root, workflow_env):
        self.root = root
        self.artifacts = list(self.ARTIFACTS)
        self.state_path = os.path.join(root, "state.json")
        self.bin = os.path.join(root, "bin")
        self.work = os.path.join(root, "work")
        self.runner_temp = os.path.join(root, "runner-temp")
        self.channel_out = os.path.join(root, "channel.out")
        for d in (self.bin, self.work, self.runner_temp):
            os.makedirs(d, exist_ok=True)
        for name, body in (("docker", STUB_DOCKER), ("cosign", STUB_COSIGN), ("gh", STUB_GH), ("git", STUB_GIT)):
            p = os.path.join(self.bin, name)
            with open(p, "w") as f:
                f.write(body.replace("#!/usr/bin/env python3", "#!" + sys.executable, 1))
            os.chmod(p, 0o755)
        # Neither curl nor git is needed by the steps the harness runs; a step that
        # reaches for the network must fail, not pass.
        for name in ("curl", "wget"):
            p = os.path.join(self.bin, name)
            with open(p, "w") as f:
                f.write("#!/bin/sh\necho 'harness: no network' >&2\nexit 7\n")
            os.chmod(p, 0o755)
        scripts = os.path.join(self.work, "scripts")
        os.makedirs(scripts, exist_ok=True)
        for s in ("mesh-node-release-channel.sh", "release-channel.sh"):
            with open(os.path.join(scripts, s), "w") as f:
                f.write(STUB_CHANNEL)
        ctx = workflow_env.get("CONTEXT")
        if ctx and not ctx.startswith("/") and ".." not in ctx:
            d = os.path.join(self.work, ctx)
            os.makedirs(d, exist_ok=True)
            with open(os.path.join(d, "smoke-test.sh"), "w") as f:
                f.write(STUB_SMOKE)
            with open(os.path.join(d, "Dockerfile"), "w") as f:
                f.write("ARG AKKOMA_VERSION=3.99.0\nARG AKKOMA_COMMIT=%s\n" % ("0" * 40))
        save_state(self.state_path, {
            "tags": {}, "manifests": {}, "signed": {}, "releases": {}, "fail": [],
            "injected": [], "log": [], "run": 0, "signed_by_run": {}, "builds": 0,
        })

    def st(self):
        return load_state(self.state_path)

    def put(self, st):
        save_state(self.state_path, st)

    def new_manifest(self, st, note):
        st["builds"] += 1
        raw = json.dumps({"schemaVersion": 2, "build": st["builds"], "note": note}, sort_keys=True)
        digest = "sha256:" + hashlib.sha256(raw.encode()).hexdigest()
        st["manifests"][digest] = raw
        return digest

    def mark(self, st, digest, kind):
        st["signed"].setdefault(digest, []).append(kind)
        st["signed_by_run"].setdefault(str(st["run"]), []).append(digest)

    def inject(self, st, kind):
        if kind in st["fail"]:
            st["injected"].append(kind)
            st["log"].append("%s -> injected failure" % kind)
            return True
        return False

    def action(self, uses, inputs, name):
        base = uses.split("@", 1)[0]
        if base not in ACTIONS:
            raise HarnessError("step %r uses %s, which the harness does not stand in for" % (name, uses))
        st = self.st()
        try:
            if base == "docker/build-push-action":
                if truthy(inputs.get("push", "false")) and inputs.get("push", "false").lower() == "true":
                    tags = [t.strip() for t in re.split(r"[\n,]", inputs.get("tags", "")) if t.strip()]
                    if not tags:
                        st["log"].append("build-push: push with no tags")
                        return False, {}
                    if self.inject(st, "push"):
                        return False, {}
                    digest = self.new_manifest(st, "pushed by run %s" % st["run"])
                    for t in tags:
                        st["tags"][t] = digest
                    st["log"].append("push %s -> %s" % (",".join(tags), digest))
                    meta = json.dumps({"image.name": ",".join(tags), "containerimage.digest": digest})
                    return True, {"digest": digest, "metadata": meta, "imageid": digest}
                return True, {"imageid": "sha256:" + "1" * 64}
            if base == "actions/upload-artifact":
                return True, {}
            if base == "actions/download-artifact":
                # --artifact PATH: each file a stubbed job would have uploaded holds the
                # digest of a per-arch manifest that job pushed; make one per file.
                if not self.artifacts:
                    raise HarnessError("step %r downloads artifacts; name the files with --artifact" % name)
                for path in self.artifacts:
                    os.makedirs(os.path.dirname(path), exist_ok=True)
                    d = self.new_manifest(st, "per-arch push by digest, run %s" % st["run"])
                    with open(path, "w") as f:
                        f.write(d + "\n")
                return True, {}
            if base == "actions/attest-build-provenance":
                if self.inject(st, "provenance"):
                    return False, {}
                d, n = inputs.get("subject-digest", ""), inputs.get("subject-name", "")
                if not re.fullmatch(r"sha256:[0-9a-f]{64}", d) or not n or d not in st["manifests"]:
                    st["log"].append("provenance: bad subject %r %r" % (n, d))
                    return False, {}
                self.mark(st, d, "provenance")
                return True, {}
            if base == "anchore/sbom-action":
                if self.inject(st, "sbom"):
                    return False, {}
                out = inputs.get("output-file")
                if out:
                    with open(out, "w") as f:
                        f.write('{"spdxVersion": "SPDX-2.3"}\n')
                return True, {}
            if base == "actions/attest-sbom":
                if self.inject(st, "sbom-attest"):
                    return False, {}
                d, n = inputs.get("subject-digest", ""), inputs.get("subject-name", "")
                if not re.fullmatch(r"sha256:[0-9a-f]{64}", d) or not n or d not in st["manifests"]:
                    st["log"].append("sbom attest: bad subject %r %r" % (n, d))
                    return False, {}
                if not os.path.exists(inputs.get("sbom-path", "")):
                    st["log"].append("sbom attest: no sbom file")
                    return False, {}
                self.mark(st, d, "sbom")
                return True, {}
            return True, {}
        finally:
            self.put(st)

    def shell(self, step, senv, github, ctx):
        body = interp(step["run"], ctx)
        shell = step.get("shell")
        script = os.path.join(self.root, "step.sh")
        with open(script, "w") as f:
            f.write(body)
        out_file = os.path.join(self.root, "github_output")
        env_file = os.path.join(self.root, "github_env")
        for p in (out_file, env_file):
            open(p, "w").close()
        if shell in (None, "bash"):
            argv = ["bash", "-e", script] if shell is None else ["bash", "--noprofile", "--norc", "-eo", "pipefail", script]
        elif shell == "sh":
            argv = ["sh", "-e", script]
        else:
            raise HarnessError("shell %r is not supported by the harness" % shell)
        env = {
            "PATH": self.bin + os.pathsep + os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": self.root, "LANG": "C.UTF-8",
            "HARNESS_STATE": self.state_path, "HARNESS_CHANNEL_OUT": self.channel_out,
            "GITHUB_OUTPUT": out_file, "GITHUB_ENV": env_file,
            "GITHUB_STEP_SUMMARY": os.path.join(self.root, "summary.md"),
            "GITHUB_EVENT_NAME": github["event_name"], "GITHUB_REF": github["ref"],
            "GITHUB_REF_NAME": github["ref_name"], "GITHUB_SHA": github["sha"],
            "GITHUB_REPOSITORY": github["repository"], "GITHUB_ACTOR": "harness",
            "GITHUB_RUN_ID": str(github["run_id"]), "GITHUB_RUN_ATTEMPT": str(github["run_attempt"]),
            "GITHUB_WORKSPACE": self.work, "RUNNER_TEMP": self.runner_temp, "CI": "true",
        }
        env.update(senv)
        p = subprocess.run(argv, cwd=self.work, env=env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
        st = self.st()
        st["log"].append("run %r -> rc %d" % (step.get("name", "?"), p.returncode))
        for line in p.stdout.decode("utf-8", "replace").splitlines():
            if line.startswith("::error::") or line.startswith("::notice::"):
                st["log"].append("   " + line[:300])
        self.put(st)
        return p.returncode == 0, parse_kv_file(out_file), parse_kv_file(env_file)


# ── scenarios ─────────────────────────────────────────────────────────────────

SHA = "0123456789abcdef0123456789abcdef01234567"
OTHER_SHA = "fedcba9876543210fedcba9876543210fedcba98"
REQUIRED = ("cosign", "provenance", "sbom")


def channel_lines(image, version, channel, sha12):
    if channel == "beta":
        tags = [version, "beta", "sha-" + sha12]
        move_minor = move_latest = "false"
    else:
        line = version.rsplit(".", 1)[0]
        tags = [version, line, "latest", "sha-" + sha12]
        move_minor = move_latest = "true"
    line = ".".join(version.split("-")[0].split(".")[:2])
    return "\n".join([
        "version=" + version, "kind=release", "channel=" + channel, "line=" + line,
        "sha12=" + sha12, "move_minor=" + move_minor, "move_latest=" + move_latest,
        "image_tags<<EOF_IMAGE_TAGS",
    ] + ["%s:%s" % (image, t) for t in tags] + ["EOF_IMAGE_TAGS"]) + "\n", ["%s:%s" % (image, t) for t in tags]


class Scenario:
    def __init__(self, args, wf, name, channel, fail_at, second, preseed_other=False):
        self.args, self.wf, self.name = args, wf, name
        self.channel, self.fail_at, self.second = channel, fail_at, second
        self.preseed_other = preseed_other
        self.version = "0.5.0-beta.2" if channel == "beta" else "0.5.0"
        self.tag = args.tag_prefix + self.version
        self.problems = []

    def github(self, event, run_id, attempt):
        return {
            "event_name": event, "ref": "refs/tags/" + self.tag, "ref_name": self.tag,
            "sha": SHA, "repository": "hugmesh/harness", "run_id": run_id,
            "run_attempt": attempt, "actor": "harness", "workflow": "harness",
        }

    def stub_jobs(self):
        stub = {"version": {"kind": "release", "version": self.version, "channel": self.channel,
                            "line": ".".join(self.version.split("-")[0].split(".")[:2]),
                            "sha12": SHA[:12], "move_latest": "true" if self.channel == "stable" else "false"}}
        _, tags = channel_lines(self.args.image, self.version, self.channel, SHA[:12])
        fill = {"{version}": self.version, "{channel}": self.channel, "{sha}": SHA, "{image}": self.args.image,
                "{latest}": "true" if self.channel == "stable" else "false", "{tags_csv}": ",".join(tags)}
        for kv in self.args.version_output:
            k, v = kv.split("=", 1)
            for a, b in fill.items():
                v = v.replace(a, b)
            stub["version"][k] = v
        for jid in self.wf["jobs"]:
            if jid in self.args.stub_job:
                stub.setdefault(jid, {})
        return stub

    def check(self, cond, msg):
        if not cond:
            self.problems.append(msg)

    def run(self):
        root = tempfile.mkdtemp(prefix="release-rerun-")
        try:
            return self._run(root)
        finally:
            if os.environ.get("HARNESS_KEEP"):
                print("   kept %s" % root)
            else:
                shutil.rmtree(root, ignore_errors=True)

    def _run(self, root):
        world = World(root, {k: str(v) for k, v in (self.wf.get("env") or {}).items()})
        image = self.args.image
        out, tags = channel_lines(image, self.version, self.channel, SHA[:12])
        with open(world.channel_out, "w") as f:
            f.write(out)
        vref = "%s:%s" % (image, self.version)
        st = world.st()
        if self.preseed_other:
            # :X.Y.Z already published from ANOTHER commit (and signed by it).
            e = world.new_manifest(st, "another commit's build")
            st["tags"][vref] = e
            st["tags"]["%s:sha-%s" % (image, OTHER_SHA[:12])] = e
            st["signed"][e] = list(REQUIRED)
            self.other_digest = e
        st["run"] = 1
        st["fail"] = [self.fail_at] if self.fail_at else []
        world.put(st)

        r1 = Run(world, self.wf, self.github("push", 1001, 1), self.stub_jobs(), stub_steps=self.args.stub_step).run()
        st = world.st()
        if self.fail_at:
            self.check(self.fail_at in st["injected"],
                       "the %s failure was never injected: no step reached it (renamed or switched off?)" % self.fail_at)
        self.trace = list(r1.trace)
        if self.preseed_other:
            self.check(r1.jobs.get(self.args.image_job, {}).get("result") == "failure",
                       ":%s was published from another commit, but the image job did not refuse" % self.version)
            self.check(st["tags"].get(vref) == self.other_digest,
                       ":%s no longer points at the other commit's digest (overwritten)" % self.version)
            self.check(not st["signed_by_run"].get("1"),
                       "the run signed or attested %s, which this commit did not build" % st["signed_by_run"].get("1"))
            self.check(self.tag not in st["releases"],
                       "a GitHub Release was created although :%s belongs to another commit" % self.version)
            self.second_run(world, r1, image, tags, vref, expect_refuse=True)
            self.invariants(world, image, vref)
            return self.problems
        if not self.fail_at:
            self.check(r1.jobs.get(self.args.release_job, {}).get("result") == "success",
                       "a clean first publish did not create the release (harness or workflow broken)")
            self.invariants(world, image, vref)
            return self.problems
        # run 1 failed at signing: the tags exist, the digest is not fully signed,
        # and no Release may exist yet.
        d = st["tags"].get(vref)
        self.check(d is not None, "run 1 never pushed :%s (the failure came too early to test a re-run)" % self.version)
        self.check(r1.jobs.get(self.args.image_job, {}).get("result") == "failure",
                   "the image job was green although %s failed (continue-on-error or a missing gate?)" % self.fail_at)
        self.check(self.tag not in st["releases"],
                   "run 1 created %s although its %s step failed" % (self.tag, self.fail_at))
        self.second_run(world, r1, image, tags, vref, expect_refuse=(self.args.expect == "refuse"))
        self.invariants(world, image, vref)
        return self.problems

    def second_run(self, world, r1, image, tags, vref, expect_refuse):
        st = world.st()
        st["run"] = 2
        st["fail"] = []
        world.put(st)
        if self.second == "dispatch":
            r2 = Run(world, self.wf, self.github("workflow_dispatch", 1002, 1), self.stub_jobs(), stub_steps=self.args.stub_step).run()
        else:
            r2 = Run(world, self.wf, self.github("push", 1001, 2), self.stub_jobs(), prior=r1.jobs, stub_steps=self.args.stub_step).run()
        self.trace += ["-- second run (%s)" % self.second] + r2.trace
        st = world.st()
        if expect_refuse:
            if self.preseed_other:
                self.check(not st["signed_by_run"].get("2"),
                           "the %s signed %s, which this commit did not build" % (self.second, st["signed_by_run"].get("2")))
                self.check(st["tags"].get(vref) == self.other_digest,
                           "the %s moved :%s off the other commit's digest" % (self.second, self.version))
                self.check(self.tag not in st["releases"],
                           "the %s created %s over another commit's image" % (self.second, self.tag))
                self.check(r2.jobs.get(self.args.image_job, {}).get("result") == "failure",
                           "the %s did not refuse an image published from another commit" % self.second)
            return
        d = st["tags"].get(vref)
        self.check(r2.jobs.get(self.args.image_job, {}).get("result") == "success",
                   "the %s after a failed %s did not repair the release (image job %s)" % (
                       self.second, self.fail_at, r2.jobs.get(self.args.image_job, {}).get("result")))
        self.check(st["tags"].get(vref) == d and d is not None,
                   "the %s re-pushed :%s (a published version must not change digest)" % (self.second, self.version))
        missing = [k for k in REQUIRED if k not in st["signed"].get(d, [])]
        self.check(not missing, "after the %s, %s@%s still lacks %s" % (self.second, vref, d, ", ".join(missing)))
        self.check(self.tag in st["releases"], "after the %s, no GitHub Release exists for %s" % (self.second, self.tag))
        for t in tags:
            self.check(st["tags"].get(t) == d, "after the %s, %s resolves to %s, not the signed %s" % (
                self.second, t, st["tags"].get(t), d))

    def invariants(self, world, image, vref):
        """Whatever the workflow did: no Release ever named an unsigned image."""
        st = world.st()
        for rtag, rel in st["releases"].items():
            d = rel["tags"].get(vref)
            if d is None:
                self.problems.append("Release %s was created while %s did not exist" % (rtag, vref))
                continue
            have = rel["signed"].get(d, [])
            missing = [k for k in REQUIRED if k not in have]
            if missing:
                self.problems.append("Release %s was created over %s@%s, which lacked %s at that moment" % (
                    rtag, vref, d, ", ".join(missing)))
            if self.channel == "beta" and "--prerelease" not in rel["args"]:
                self.problems.append("beta Release %s is not a prerelease" % rtag)
        latest = st["tags"].get("%s:latest" % image)
        if latest and self.channel == "beta":
            self.problems.append("a beta run moved :latest")


def scenarios(args, wf):
    out = []
    for channel in ("stable", "beta"):
        out.append(Scenario(args, wf, "%s: clean first publish" % channel, channel, None, None))
        for fail_at in ("cosign", "provenance", "sbom-attest"):
            for second in ("dispatch", "rerun-failed"):
                out.append(Scenario(args, wf, "%s: %s fails, then %s" % (channel, fail_at, second),
                                    channel, fail_at, second))
        for second in ("dispatch", "rerun-failed"):
            out.append(Scenario(args, wf, "%s: :X.Y.Z from another commit, push then %s" % (channel, second),
                                channel, None, second, preseed_other=True))
    return out


def self_test():
    """The expression rules the scenarios depend on, checked against GitHub's
    documented behaviour. A wrong rule here would make every scenario lie."""
    failed = [False]
    steps = {"build": {"outcome": "failure", "conclusion": "failure", "outputs": {}},
             "exists": {"outcome": "success", "conclusion": "success", "outputs": {"skip": "true"}},
             "s": {"outcome": "success", "conclusion": "success", "outputs": {}}}

    def status(fn):
        return {"always": True, "cancelled": False, "failure": failed[0]}.get(fn, not failed[0])

    ctx = {"steps": steps, "needs": {"version": {"result": "success", "outputs": {"kind": "release"}}},
           "github": {"ref": "refs/tags/mesh-node-v1.0.0", "event_name": "push"}, "env": {},
           "secrets": {}, "runner": {}, "matrix": {}, "vars": {}, "inputs": {}, "job": {},
           "__status__": status}
    cases = [
        (None, False, True),                                   # no if: success()
        (None, True, False),                                   # ... after a failed step
        ("steps.s.outcome == 'success'", True, False),         # implicit success() &&
        ("always() && steps.s.outcome == 'success'", True, True),
        ("failure()", True, True),
        ("steps.build.outcome == 'success' || steps.exists.outputs.skip == 'true'", False, True),
        ("steps.build.outcome == 'success'", False, False),
        ("steps.exists.outputs.skip != 'true'", False, False),
        ("steps.missing.outputs.skip != 'true'", False, True),  # a missing output is ''
        ("steps.exists.outputs.skip == 'TRUE'", False, True),   # strings compare case-insensitively
        ("needs.version.outputs.kind == 'release'", False, True),
        ("startsWith(github.ref, 'refs/tags/mesh-node-v')", False, True),
        ("${{ !(github.event_name == 'push') }}", False, False),
        ("github.event_name == 'push' && !contains(github.ref, 'beta')", False, True),
    ]
    bad = 0
    for cond, fail_before, want in cases:
        failed[0] = fail_before
        got = eval_if(cond, ctx)
        if got != want:
            bad += 1
            print("not ok - expression %r (after a failure: %s): got %s, want %s" % (cond, fail_before, got, want))
    for text, want in (("a=1\nb<<EOF\nx\ny\nEOF\n", {"a": "1", "b": "x\ny"}),):
        fd, path = tempfile.mkstemp()
        with os.fdopen(fd, "w") as f:
            f.write(text)
        got = parse_kv_file(path)
        os.unlink(path)
        if got != want:
            bad += 1
            print("not ok - GITHUB_OUTPUT parse: got %r, want %r" % (got, want))
    print("== harness self-test: %d of %d rule(s) held ==" % (len(cases) + 1 - bad, len(cases) + 1))
    return 0 if bad == 0 else 1


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--workflow", required=True)
    ap.add_argument("--image", required=True, help="the image the workflow publishes, ghcr.io/hugmesh/NAME")
    ap.add_argument("--tag-prefix", required=True, help="the git tag prefix, e.g. mesh-node-v or v")
    ap.add_argument("--expect", choices=("repair", "refuse"), default="repair",
                    help="repair: a re-run after a signing failure must sign and release; "
                         "refuse: it may refuse instead (the mod-bff shape)")
    ap.add_argument("--stub-job", action="append", default=[],
                    help="a job to treat as green without running it (e.g. a unit-test job)")
    ap.add_argument("--stub-step", action="append", default=[],
                    help="a step (by its exact name) to treat as green without running it: a check that "
                         "needs the network or a real image, such as a base-image pull or a boot test. "
                         "A step that pushes, signs, attests, inspects the registry or creates the "
                         "Release is refused, so the signing path itself is never stubbed")
    ap.add_argument("--version-output", action="append", default=[],
                    help="KEY=VALUE added to the stubbed version job's outputs; {version}, {channel}, "
                         "{latest}, {sha}, {image} and {tags_csv} (the scenario's image tags, comma-joined) "
                         "are filled in per scenario (e.g. tags, latest, gateway_image)")
    ap.add_argument("--matrix", action="append", default=[],
                    help="KEY=VALUE: the matrix leg to run, for an image job with a matrix (one image "
                         "per leg). Give every key of one `include:` entry, and that leg's image as --image")
    ap.add_argument("--artifact", action="append", default=[],
                    help="a file that a download-artifact step writes, holding the digest of a per-arch "
                         "image a stubbed build job pushed by digest (e.g. /tmp/digests/amd64)")
    ap.add_argument("--image-job", default="image", help="the job that pushes and signs the image")
    ap.add_argument("--release-job", default="github-release", help="the job that creates the Release")
    ap.add_argument("--only", help="run only scenarios whose name contains this")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()
    with open(args.workflow) as f:
        wf = yaml.safe_load(f)
    Run.MATRIX = dict(kv.split("=", 1) for kv in args.matrix)
    World.ARTIFACTS = list(args.artifact)
    if not isinstance(wf, dict) or "jobs" not in wf:
        print("FATAL: %s has no jobs" % args.workflow)
        return 2
    for need in (args.image_job, args.release_job):
        if need not in wf["jobs"]:
            print("FATAL: %s has no %r job" % (args.workflow, need))
            return 2
    passed = failed = 0
    for sc in scenarios(args, wf):
        if args.only and args.only not in sc.name:
            continue
        try:
            problems = sc.run()
        except HarnessError as e:
            print("FATAL: %s: %s" % (sc.name, e))
            return 2
        if problems:
            failed += 1
            print("not ok - %s" % sc.name)
            for p in problems:
                print("    %s" % p)
            if args.verbose:
                for t in getattr(sc, "trace", []):
                    print("      | %s" % t)
        else:
            passed += 1
            print("ok - %s" % sc.name)
            if args.verbose:
                for t in getattr(sc, "trace", []):
                    print("      | %s" % t)
    unused = sorted(set(args.stub_step) - STUBBED_SEEN)
    if unused:
        print("FATAL: --stub-step named no step that ran: %s" % ", ".join(unused))
        return 2
    if args.stub_step:
        print("   stubbed (not run): %s" % "; ".join(sorted(STUBBED_SEEN)))
    print("== %s: %d scenario(s) held, %d did not ==" % (os.path.basename(args.workflow), passed, failed))
    if passed + failed == 0:
        print("FATAL: no scenario ran")
        return 2
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
