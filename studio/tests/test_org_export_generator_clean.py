"""The go-live org export (core/org_export.py) refuses a whole repository when one kept
file holds a banned marker. On 2026-12-20 it refused this repository for four fake test
values: an AWS-shaped key in tests/cloud-deploy/test-cloud-deploy-driver.sh, a co-author
phrase in tests/scripts/test-local-ai-primer.sh and two GitHub-shaped tokens in
tests/scripts/test-stack-clone-credential.sh. Those tests now build the values at run
time. This test runs the export's own scan and exclusion over every tracked file, so the
next such fixture fails here instead of at the operator's export.

It also pins that the stack clone creates the four Maven library checkouts the export
snapshots (a missing one was refused as "missing source")."""
import os
import re
import subprocess

import pytest

from hugmesh_studio.core import org_export

GENERATOR_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))


def _tracked():
    try:
        out = subprocess.run(["git", "ls-files", "-z"], cwd=GENERATOR_DIR,
                             capture_output=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError):
        pytest.skip("not a git checkout")
    return [p for p in out.decode("utf-8", "replace").split("\0") if p]


def test_no_kept_file_holds_a_banned_marker():
    hits = []
    for rel in _tracked():
        if org_export._excluded_reason(rel, GENERATOR_DIR):
            continue
        path = os.path.join(GENERATOR_DIR, rel)
        if not os.path.isfile(path) or os.path.islink(path):
            continue
        labels, _text, _clean = org_export._scan_file(path)
        if labels:
            hits.append(f"{rel}: {', '.join(labels)}")
    assert not hits, ("the org export would refuse hugmesh-generator for: "
                      + "; ".join(hits)
                      + " (build fake values at run time, e.g. printf 'AKIA%s' ...)")


def test_the_scan_still_catches_a_literal_fixture(tmp_path):
    """Control: the scan this test relies on sees the shapes the old fixtures had."""
    p = tmp_path / "t.sh"
    p.write_text('K=AKIA' + 'TESTFAKEKEY00000\nT=gho_' + 'F' * 40 + '\n', encoding="utf-8")
    labels, _t, _c = org_export._scan_file(str(p))
    assert "AWS access key" in labels and "GitHub token" in labels


def test_stack_clone_creates_the_maven_library_checkouts():
    with open(os.path.join(GENERATOR_DIR, "scripts", "clone-all-repos.sh"), encoding="utf-8") as fh:
        body = re.search(r"^REPOS=\((.*?)^\)", fh.read(), re.S | re.M).group(1)
    cloned = {ln.strip() for ln in body.splitlines() if ln.strip() and not ln.strip().startswith("#")}
    for lib in ("hugmesh-build-config", "hugmesh-parent", "hugmesh-commons", "hugmesh-auth-core"):
        assert lib in cloned, f"{lib} is in scripts/release/repos.tsv but the stack clone never creates it"
