"""The Studio's per-node network fields reach the builder argv on x86/rpi5 only, secrets as file paths."""
from __future__ import annotations

import sys
import pathlib
import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from hugmesh_studio.core import config as C   # noqa: E402


def _args(**kw):
    base = dict(platform="x86", role="backend", mode="mesh")
    base.update(kw)
    c = C.ImageConfig(**base)
    c.validate_identity()
    return c.to_cli_args()


def test_wifi_vpn_and_discovery_emit_flags():
    a = _args(wifi_ssid="Home", wifi_psk_file="/k/psk", wifi_hidden=True, wifi_delivery="usb",
              network_stage_dir="/k/n", vpn_conf_file="/k/wg.conf", discovery_methods="mdns,addr",
              discovery_addr="10.0.0.5:7443")
    for flag, val in (("--wifi-ssid", "Home"), ("--wifi-psk-file", "/k/psk"), ("--wifi-delivery", "usb"),
                      ("--vpn-conf-file", "/k/wg.conf"), ("--discovery-methods", "mdns,addr"),
                      ("--discovery-addr", "10.0.0.5:7443"), ("--network-stage-dir", "/k/n")):
        assert a[a.index(flag) + 1] == val
    assert "--wifi-hidden" in a


def test_default_emits_nothing():
    a = _args()
    assert not [x for x in a if x.startswith(("--wifi", "--vpn", "--discovery", "--network-stage"))]


def test_other_platforms_never_get_the_flags():
    a = _args(platform="frite", role="desktop", wifi_ssid="Home", wifi_psk_file="/k/psk")
    assert "--wifi-ssid" not in a


@pytest.mark.parametrize("kw", [{"wifi_ssid": "Home"}, {"wifi_psk_file": "/k/p"}, {"wifi_delivery": "email"},
                                {"discovery_methods": "mdns,dns"}, {"discovery_onion": "x.com"}])
def test_bad_combinations_are_refused(kw):
    with pytest.raises(C.IdentityValidationError):
        _args(**kw)
