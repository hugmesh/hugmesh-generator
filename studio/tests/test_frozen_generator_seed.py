"""The MSI, the Linux tarball and the macOS .dmg carry the generator seed (like the Flatpak).

Until 0.6.1 only the Flatpak shipped the hugmesh-generator tree; an operator who installed
the MSI, the tarball or the .dmg opened on "not a hugmesh-generator checkout" with nothing
to point at. All three wrap ONE PyInstaller onedir, so the spec writes the seed into it
(share/hugmesh-studio/) and managed_generator finds it through sys._MEIPASS.
"""
from __future__ import annotations

import os
import re
import sys

from hugmesh_studio.core import managed_generator

HERE = os.path.dirname(os.path.abspath(__file__))
STUDIO = os.path.dirname(HERE)
SPEC = open(os.path.join(STUDIO, "packaging", "hugmesh-studio.spec"), encoding="utf-8").read()
WORKFLOW = open(os.path.join(os.path.dirname(STUDIO), ".github", "workflows",
                             "studio-release.yml"), encoding="utf-8").read()


def test_a_frozen_bundle_looks_inside_itself_for_the_seed(monkeypatch, tmp_path):
    monkeypatch.delenv(managed_generator.SEED_ENV, raising=False)
    monkeypatch.setattr(sys, "frozen", True, raising=False)
    monkeypatch.setattr(sys, "_MEIPASS", str(tmp_path), raising=False)
    inside = os.path.join(str(tmp_path), managed_generator.SEED_SUBDIR)
    assert inside in managed_generator.seed_candidates()
    os.makedirs(inside)
    for name in (managed_generator.SEED_ARCHIVE, managed_generator.SEED_META):
        open(os.path.join(inside, name), "w").close()
    assert managed_generator.seed_dir() == inside


def test_a_git_that_stalls_ends_with_a_reason(monkeypatch, tmp_path):
    """#1797's Windows check stood still in here until the job was cancelled."""
    import subprocess
    import pytest
    sys.path.insert(0, os.path.join(STUDIO, "packaging"))
    try:
        import make_generator_seed as seed
    finally:
        sys.path.pop(0)
    real = subprocess.Popen

    def stalled(argv, **kw):
        if "archive" in argv:
            argv = [sys.executable, "-c", "import time; time.sleep(60)"]
        return real(argv, **kw)

    monkeypatch.setattr(seed.subprocess, "Popen", stalled)
    monkeypatch.setattr(seed, "ARCHIVE_LIMIT", 1)
    with pytest.raises(seed.SeedError, match="did not finish within 1 seconds"):
        seed.make(str(tmp_path / "out"), repo=os.path.dirname(STUDIO), force=True)


def test_an_unfrozen_run_does_not_look_in_a_meipass(monkeypatch, tmp_path):
    monkeypatch.delenv(managed_generator.SEED_ENV, raising=False)
    monkeypatch.delattr(sys, "frozen", raising=False)
    monkeypatch.setattr(sys, "_MEIPASS", str(tmp_path), raising=False)
    assert os.path.join(str(tmp_path), managed_generator.SEED_SUBDIR) \
        not in managed_generator.seed_candidates()


def test_the_spec_freezes_the_seed_into_the_bundle():
    assert "_seed_datas()" in SPEC
    assert re.search(r"datas=_package_data\(\) \+ tz_datas \+ _seed_datas\(\)", SPEC)
    # the destination is the one the lookup searches
    assert 'SEED_DEST = os.path.join("share", "hugmesh-studio")' in SPEC
    assert managed_generator.SEED_SUBDIR == os.path.join("share", "hugmesh-studio")
    # a failed seed fails the freeze; it is never a silent, smaller installer
    assert "raise SystemExit(" in SPEC.split("def _seed_datas")[1].split("SEED_DEST")[0] \
        or "raise SystemExit(" in SPEC.split("def _seed_datas")[1]


def test_no_release_job_opts_out_of_the_seed():
    assert "HUGMESH_STUDIO_NO_SEED" not in WORKFLOW
    for script in ("build-macos-app.sh", "build-msi-wine.sh"):
        text = open(os.path.join(STUDIO, "packaging", script), encoding="utf-8").read()
        assert "HUGMESH_STUDIO_NO_SEED" not in text, script
