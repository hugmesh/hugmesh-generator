"""The Studio's Wi-Fi radio flag: builders default to ON for a desktop image and OFF for a node (#1537), so
nothing is emitted for the default, --enable-wifi turns a node's on and --disable-wifi locks a desktop's off."""
from __future__ import annotations

import pathlib
import sys

import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from hugmesh_studio.core.config import ImageConfig   # noqa: E402

DESK = [("x86", "laptop"), ("rpi5", "rpi5-desktop"), ("frite", "frite")]


def _flags(**kw):
    return [a for a in ImageConfig(**kw).to_cli_args() if a in ("--enable-wifi", "--disable-wifi")]


@pytest.mark.parametrize("platform,role", DESK)
def test_a_desktop_can_be_locked_off(platform, role):
    assert _flags(platform=platform, role=role) == []
    assert _flags(platform=platform, role=role, disable_wifi=True) == ["--disable-wifi"]
    assert _flags(platform=platform, role=role, disable_wifi=True, enable_wifi=True) == ["--enable-wifi"]


def test_a_node_never_gets_the_lock_and_an_image_with_a_network_keeps_its_radio():
    assert _flags(platform="x86", role="backend", mode="mesh", disable_wifi=True) == []
    assert _flags(platform="x86", role="laptop", disable_wifi=True, wifi_ssid="Home", wifi_open=True) == []


def test_every_desktop_builder_parses_the_flag():
    root = pathlib.Path(__file__).resolve().parents[2]
    for b in ("x86-host", "rpi5", "frite", "jetson", "orangepi5", "orangepi4-lts"):
        assert "--disable-wifi) ENABLE_WIFI=false" in (root / f"build-{b}-stage4.sh").read_text(), b
