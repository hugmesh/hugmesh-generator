"""packaging/record_seed.py: a bundle is named as carrying the generator only on proof."""
from __future__ import annotations

import importlib.util
import json
import os

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location(
    "record_seed", os.path.join(os.path.dirname(HERE), "packaging", "record_seed.py"))
rs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rs)

GOOD = {"seed": "/b/share/hugmesh-studio", "generator_dir": "/h/g", "problems": [],
        "placed": {"path": "/h/g", "error": ""}}


def _write(tmp_path, report):
    path = tmp_path / "self-check.json"
    path.write_text(json.dumps(report))
    return str(path)


def test_a_complete_proof_names_the_file(tmp_path, monkeypatch):
    out = tmp_path / "out"
    monkeypatch.setenv("GITHUB_OUTPUT", str(out))
    assert rs.main(["r", _write(tmp_path, GOOD), "x.msi"]) == 0
    assert out.read_text() == "generator_seed=x.msi\n"


def test_every_shortfall_writes_an_empty_value(tmp_path, monkeypatch):
    cases = {
        "no seed": {**GOOD, "seed": ""},
        "placed error": {**GOOD, "placed": {"path": "/h/g", "error": "disk full"}},
        "no placed path": {**GOOD, "placed": {"path": "", "error": ""}},
        "checked another tree": {**GOOD, "generator_dir": "/home/me/clone"},
        "problems": {**GOOD, "problems": ["make target missing"]},
    }
    for label, report in cases.items():
        out = tmp_path / f"out-{label.replace(' ', '-')}"
        monkeypatch.setenv("GITHUB_OUTPUT", str(out))
        assert rs.main(["r", _write(tmp_path, report), "x.msi"]) == 0, label
        assert out.read_text() == "generator_seed=\n", label


def test_unreadable_or_foreign_reports_prove_nothing(tmp_path, monkeypatch):
    monkeypatch.setenv("GITHUB_OUTPUT", str(tmp_path / "o1"))
    assert rs.main(["r", str(tmp_path / "missing.json"), "x.msi"]) == 0
    assert (tmp_path / "o1").read_text() == "generator_seed=\n"
    bad = tmp_path / "list.json"
    bad.write_text("[1, 2]")
    monkeypatch.setenv("GITHUB_OUTPUT", str(tmp_path / "o2"))
    assert rs.main(["r", str(bad), "x.msi"]) == 0
    assert (tmp_path / "o2").read_text() == "generator_seed=\n"


def test_usage_error():
    assert rs.main(["r"]) == 2
