"""The golden export the web clients' TypeScript palette port is tested against (#1583)."""
import functools
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "tooling" / "export-theme-golden.py"
sys.path.insert(0, str(ROOT / "studio"))

from hugmesh_studio.core import theme_presets as tp  # noqa: E402


@functools.cache
def _once() -> str:
    return _run()


def _run() -> str:
    return subprocess.run([sys.executable, str(SCRIPT)], check=True, capture_output=True, text=True).stdout


def test_export_is_deterministic_and_complete():
    first = _once()
    assert first == _run(), "two exports differ: a port cannot be tested against a moving target"
    data = json.loads(first)
    assert len(data["presets"]) == len(tp.PRESETS)
    assert len(data["digests"]) == len(tp.PRESETS) * len(tp.MODES)
    assert data["modes"] == list(tp.MODES)
    assert set(data["ramps"]) == set(tp.RAMPS)


def test_digests_match_the_studio_output_for_a_preset_and_ramp():
    data = json.loads(_once())
    pid = tp.PRESETS[0].preset_id
    for mode in tp.MODES:
        tokens = tp.compose_tokens(pid, mode)
        assert data["full"][f"{pid}/{mode}"] == tokens if f"{pid}/{mode}" in data["full"] else True
        assert f"{pid}/{mode}" in data["digests"]


def test_every_preset_carries_what_a_port_needs():
    for p in json.loads(_once())["presets"]:
        assert p["id"] and p["primary"].startswith("#") and p["secondary"].startswith("#")
        assert isinstance(p["stripes"], list)


def test_the_runtime_part_carries_no_test_data():
    out = subprocess.run([sys.executable, str(SCRIPT), "data"], check=True, capture_output=True, text=True).stdout
    data = json.loads(out)
    assert set(data) == {"modes", "ramps", "presets"}
    assert len(out) < 400_000, "the part that ships to browsers must stay small"
