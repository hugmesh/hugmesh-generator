"""--linux-firmware / --extra-drivers: the Studio side of the desktop firmware + "Additional
drivers" feature. The mirror table must equal scripts/_extra-drivers-lib.sh (the builders'
source of truth), and the emitted argv must only ever carry the NON-default."""
import subprocess
from pathlib import Path

import pytest

from hugmesh_studio.core import extra_drivers as xd
from hugmesh_studio.core.config import PLATFORM_FIELD_SUPPORT, ImageConfig

REPO = Path(__file__).resolve().parents[2]
LIB = REPO / "scripts" / "_extra-drivers-lib.sh"
DESKTOP_PLATFORMS = ("x86", "rpi5", "frite", "jetson", "orangepi5", "orangepi4-lts")


def _shell(expr: str) -> str:
    return subprocess.run(["bash", "-c", f"source {LIB}; {expr}"], check=True,
                          capture_output=True, text=True).stdout


def test_mirror_matches_the_shell_catalog():
    shell = [l.split("|", 1) for l in _shell(
        'for i in $(xd_ids); do printf "%s|%s\\n" "$i" "$(xd_describe $i)"; done').splitlines()]
    assert [tuple(r) for r in shell] == list(xd.EXTRA_DRIVERS)


def test_normalize_matches_the_shell():
    assert _shell('xd_normalize "bt-uart wifi-sdio,bt-uart"').strip() == xd.join_ids(
        xd.parse_ids("bt-uart wifi-sdio,bt-uart"))


def test_unknown_ids_are_reported():
    assert xd.unknown_ids("bt-uart,nope,also-nope") == ["nope", "also-nope"]


@pytest.mark.parametrize("platform", DESKTOP_PLATFORMS)
def test_defaults_emit_nothing(platform):
    c = ImageConfig()
    c.platform = platform
    a = c.to_cli_args()
    assert "--no-linux-firmware" not in a and "--extra-drivers" not in a


@pytest.mark.parametrize("platform", DESKTOP_PLATFORMS)
def test_non_defaults_are_emitted(platform):
    c = ImageConfig()
    c.platform = platform
    c.linux_firmware = False
    c.extra_drivers = "camera-mipi bt-uart"
    a = c.to_cli_args()
    assert "--no-linux-firmware" in a
    assert a[a.index("--extra-drivers") + 1] == "camera-mipi,bt-uart"


def test_fields_are_scoped_to_the_desktop_builders():
    for f in ("linux_firmware", "extra_drivers"):
        assert tuple(PLATFORM_FIELD_SUPPORT[f]) == DESKTOP_PLATFORMS
