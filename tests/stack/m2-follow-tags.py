#!/usr/bin/env python3
"""m2-follow-tags.py: the net.hugmesh library versions the cloned services ask for that
tests/stack/m2-bootstrap.sh's PINS table does not list, resolved to the library repo's
release tag (v<version>) so the bootstrap can build them without a hand edit.

WHY. PINS is written by hand, and every consumer release has outrun it the same way:
a BFF bumps its <parent> (2026-12-20: hugmesh-admin-bff-api main moved to
hugmesh-parent 2.10.0-beta.4), the registry does not serve it, and the image build dies
with "Non-resolvable parent POM ... hugmesh-parent:pom:<v> (absent)". A Studio user
cannot fix that; they cannot even tell what broke. The library repos now publish every
release as an annotated tag v<version>, so the version a consumer names is enough to
find the commit to build. PINS still wins wherever it lists a coordinate.

Reads PINS lines (repo|sha|artifact|version|kind|group) on stdin.

  --check   offline: print "missing ..." for each wanted coordinate that is neither in
            PINS nor in the m2 cache, exit 1 when there is one. No network.
  (default) print extra PIN lines, in build order, for every coordinate that is wanted,
            not in PINS and not cached, following each one's own <parent> and (for a
            parent pom) the library versions it manages. Exit 3 naming any coordinate
            with no release tag; exit 4 when the remote could not be asked at all.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

GROUP = "net.hugmesh"
GROUP_PATH = "net/hugmesh"
# artifactId -> (repo, kind, build rank). The rank is the order m2-bootstrap.sh's PINS
# comment gives: build-config (the parent's plugin dep) first, then the parent, then the
# libraries that have it as their <parent>.
KNOWN = {
    "hugmesh-build-config": ("hugmesh-build-config", "jar", 0),
    "hugmesh-parent": ("hugmesh-parent", "pom", 1),
    "hugmesh-commons": ("hugmesh-commons", "jar+tests", 2),
    "hugmesh-auth-core": ("hugmesh-auth-core", "jar", 3),
}
_PROP = re.compile(r"\$\{([^}]+)\}")


def _local(tag: str) -> str:
    return tag.rsplit("}", 1)[-1]


def _child(el, name):
    for c in el:
        if _local(c.tag) == name:
            return c
    return None


def _text(el, name):
    c = _child(el, name) if el is not None else None
    return (c.text or "").strip() if c is not None and c.text else ""


def pom_wants(text: str) -> tuple[str, str, set[tuple[str, str]]]:
    """(own artifactId, own version, {(artifactId, version)} of net.hugmesh coordinates
    this pom names with a version it can resolve itself). A parent pom's
    <artifact>.version properties count too: they are what its children inherit."""
    root = ET.fromstring(text)
    props = {}
    pe = _child(root, "properties")
    if pe is not None:
        for c in pe:
            if c.text:
                props[_local(c.tag)] = c.text.strip()

    def resolve(v: str) -> str:
        for _ in range(5):
            nv = _PROP.sub(lambda m: props.get(m.group(1), m.group(0)), v)
            if nv == v:
                break
            v = nv
        return "" if "${" in v else v

    out: set[tuple[str, str]] = set()
    par = _child(root, "parent")
    if par is not None and _text(par, "groupId") == GROUP:
        v = resolve(_text(par, "version"))
        if v:
            out.add((_text(par, "artifactId"), v))
    for el in root.iter():
        if _local(el.tag) not in ("dependency", "plugin"):
            continue
        if _text(el, "groupId") != GROUP:
            continue
        v = resolve(_text(el, "version"))
        if v:
            out.add((_text(el, "artifactId"), v))
    for art in KNOWN:
        v = props.get(f"{art}.version")
        if v and "${" not in v:
            out.add((art, v))
    own_v = resolve(_text(root, "version")) or (resolve(_text(par, "version")) if par is not None else "")
    return _text(root, "artifactId"), own_v, out


def cached(m2: str, art: str, ver: str, kind: str) -> bool:
    base = os.path.join(m2, GROUP_PATH, art, ver, f"{art}-{ver}")
    if not os.path.isfile(base + ".pom"):
        return False
    if kind == "pom":
        return True
    if not os.path.isfile(base + ".jar"):
        return False
    return kind != "jar+tests" or os.path.isfile(base + "-tests.jar")


def consumer_wants(stack_src: str) -> set[tuple[str, str]]:
    out: set[tuple[str, str]] = set()
    if not os.path.isdir(stack_src):
        return out
    for name in sorted(os.listdir(stack_src)):
        p = os.path.join(stack_src, name, "pom.xml")
        if name in KNOWN or not os.path.isfile(p):
            continue
        try:
            with open(p, encoding="utf-8") as fh:
                out |= pom_wants(fh.read())[2]
        except (OSError, ET.ParseError) as exc:
            print(f"m2-follow-tags: skipped {p}: {exc}", file=sys.stderr)
    return {(a, v) for a, v in out if a in KNOWN}


def git(*args: str, cwd: str | None = None) -> str:
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, timeout=300)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout).strip() or f"git {args[0]} failed")
    return r.stdout


def tag_commit(git_base: str, repo: str, ver: str) -> str:
    """The commit the release tag v<ver> names (peeled when annotated), or ""."""
    tag = f"refs/tags/v{ver}"
    out = git("ls-remote", f"{git_base}/{repo}.git", tag, tag + "^{}")
    plain = peeled = ""
    for line in out.splitlines():
        sha, _, ref = line.partition("\t")
        if ref == tag + "^{}":
            peeled = sha
        elif ref == tag:
            plain = sha
    return peeled or plain


def pom_at(src_dir: str, git_base: str, repo: str, ver: str, sha: str) -> str:
    d = os.path.join(src_dir, repo)
    if not os.path.isdir(os.path.join(d, ".git")):
        git("init", "-q", d)
        git("-C", d, "remote", "add", "origin", f"{git_base}/{repo}.git")
    git("-C", d, "remote", "set-url", "origin", f"{git_base}/{repo}.git")
    git("-C", d, "fetch", "-q", "--depth", "1", "origin", f"refs/tags/v{ver}")
    return git("-C", d, "show", f"{sha}:pom.xml")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--stack-src", required=True)
    ap.add_argument("--m2-repo", required=True)
    ap.add_argument("--src-dir", default="")
    ap.add_argument("--git-base", default="https://github.com/hugmesh")
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args()

    pinned: set[tuple[str, str]] = set()
    for line in sys.stdin.read().splitlines():
        f = line.split("|")
        if len(f) >= 6:
            pinned.add((f[2], f[3]))

    def needed(art: str, ver: str) -> bool:
        return (art, ver) not in pinned and not cached(a.m2_repo, art, ver, KNOWN[art][1])

    wanted = consumer_wants(a.stack_src)
    if a.check:
        miss = sorted(w for w in wanted if needed(*w))
        for art, ver in miss:
            print(f"missing from {a.m2_repo}: {GROUP}:{art}:{ver} (not in PINS; asked for by a service in {a.stack_src})")
        return 1 if miss else 0

    todo = sorted(w for w in wanted if needed(*w))
    seen: set[tuple[str, str]] = set(todo)
    extra: list[tuple[int, str, str, str, str]] = []
    no_tag: list[str] = []
    while todo:
        art, ver = todo.pop(0)
        repo, kind, rank = KNOWN[art]
        try:
            sha = tag_commit(a.git_base, repo, ver)
        except (RuntimeError, OSError, subprocess.TimeoutExpired) as exc:
            print(f"m2-follow-tags: could not ask {a.git_base}/{repo} for its tags: {exc}", file=sys.stderr)
            return 4
        if not sha:
            no_tag.append(f"{GROUP}:{art}:{ver} (no tag v{ver} on {a.git_base}/{repo})")
            continue
        try:
            text = pom_at(a.src_dir, a.git_base, repo, ver, sha)
            own_art, own_ver, deps = pom_wants(text)
        except (RuntimeError, OSError, subprocess.TimeoutExpired, ET.ParseError) as exc:
            print(f"m2-follow-tags: could not read {repo}@v{ver}'s pom.xml: {exc}", file=sys.stderr)
            return 4
        if (own_art, own_ver) != (art, ver):
            no_tag.append(f"{GROUP}:{art}:{ver} (tag v{ver} on {repo} builds {own_art}:{own_ver})")
            continue
        extra.append((rank, art, ver, repo, sha))
        for dep in sorted(deps):
            if dep[0] in KNOWN and dep not in seen and needed(*dep):
                seen.add(dep)
                todo.append(dep)
    if no_tag:
        for n in no_tag:
            print(f"m2-follow-tags: cannot build {n}", file=sys.stderr)
        return 3
    # Stable: rank first, then the order found (a parent found while following a library
    # still builds before that library).
    for _rank, art, ver, repo, sha in sorted(extra, key=lambda e: e[0]):
        print(f"{repo}|{sha}|{art}|{ver}|{KNOWN[art][1]}|{GROUP_PATH}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
