"""The two theme exports admin-ui vendors must list the same themes (#1583).

hugmesh-admin-ui keeps two copies made by this repo's exporters: the catalogue module its theme
policy page lists (scripts/tooling/export-theme-catalogue.py) and the derivation data its preview
reads (scripts/tooling/export-theme-golden.py data). Its theme-catalogue.spec.ts checks that the two
copies agree, so it catches a copy that was not re-vendored (the policy page once listed 380 of the
892 themes members could pick). This file holds the exporters to the same promise: every preset, in
the Studio's order, with the same label, effect and font in both.
"""
import json
import subprocess
import sys
from pathlib import Path

from hugmesh_studio.core import theme_presets as tp

TOOLING = Path(__file__).resolve().parents[2] / "scripts" / "tooling"


def _run(*args: str) -> str:
    return subprocess.run([sys.executable, *args], check=True, capture_output=True, text=True).stdout


def _catalogue_rows() -> tuple[list[dict], list[str]]:
    out = _run(str(TOOLING / "export-theme-catalogue.py"))
    rows = [json.loads(line.strip().rstrip(",")) for line in out.splitlines() if line.strip().startswith('{"id"')]
    ramps = next(line for line in out.splitlines() if line.startswith("export const THEME_RAMPS = "))
    return rows, json.loads(ramps.split(" = ", 1)[1].removesuffix(" as const;"))


def test_catalogue_export_lists_every_preset_in_order():
    rows, _ramps = _catalogue_rows()
    assert [r["id"] for r in rows] == [p.preset_id for p in tp.PRESETS]


def test_catalogue_export_and_derivation_data_agree():
    rows, ramps = _catalogue_rows()
    data = json.loads(_run(str(TOOLING / "export-theme-golden.py"), "data"))
    assert [r["id"] for r in rows] == [p["id"] for p in data["presets"]]
    differ = [r["id"] for r, p in zip(rows, data["presets"])
              if (r["label"], r["effect"], r["font"]) != (p["label"], p["effect"], p["font"])]
    assert differ == []
    assert ramps == data["modes"] == list(tp.MODES)
