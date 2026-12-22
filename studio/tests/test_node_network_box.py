"""The Network page's Wi-Fi/VPN/discovery box: collects into the config, refuses inline, reads the host via nmcli (stubbed)."""
from __future__ import annotations

import os
import sys
import pathlib
import subprocess

import pytest

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
# CI's Qt-free leg has no binding: skip there, as the other GUI test files do
pytest.importorskip("hugmesh_studio.gui.qt", reason="no Qt binding (PySide6/PyQt6) installed")

from hugmesh_studio.gui.qt import QtWidgets                          # noqa: E402
from hugmesh_studio.gui.pages import _node_network_box as nb         # noqa: E402
from hugmesh_studio.core import config as C, node_network            # noqa: E402

_app = QtWidgets.QApplication.instance() or QtWidgets.QApplication([])


def _cfg(**kw):
    return C.ImageConfig(**dict(dict(platform="x86", role="backend", mode="mesh"), **kw))


def test_manual_wifi_and_discovery_collect(tmp_path):
    psk = tmp_path / "p"; psk.write_text("passphrase-123")
    b = nb.NodeNetworkBox(); b.wifi_source.setCurrentIndex(b.wifi_source.findData("manual"))
    b.wifi_ssid.setText("Home"); b.wifi_psk.setText(str(psk)); b.wifi_hidden.setChecked(True)
    b.d_onion.setChecked(False); b.d_addr_text.setText("10.0.0.5")
    c = _cfg()
    assert b.apply(c) is True
    assert (c.wifi_ssid, c.wifi_psk_file, c.wifi_hidden) == ("Home", str(psk), True)
    assert c.discovery_methods == "mdns,addr" and c.discovery_addr == "10.0.0.5"
    assert "--wifi-ssid" in c.to_cli_args()


def test_a_protected_wifi_without_a_file_is_refused_inline():
    b = nb.NodeNetworkBox(); b.wifi_source.setCurrentIndex(b.wifi_source.findData("manual")); b.wifi_ssid.setText("Home")
    assert b.apply(_cfg()) is False and b.note.isVisible() is False or b.note.text()
    assert b.note.text()


def test_no_discovery_method_is_refused():
    b = nb.NodeNetworkBox()
    for w in (b.d_mdns, b.d_addr, b.d_onion):
        w.setChecked(False)
    assert b.apply(_cfg()) is False and "at least one" in b.note.text()


def test_the_box_checks_only_its_own_fields():
    """A value elsewhere on the Network page (a domain the page shows without refusing)
    never makes this box refuse Next: the box checks only Wi-Fi, VPN and discovery."""
    b = nb.NodeNetworkBox()
    c = _cfg(cluster_domain="not a domain!")
    assert b.apply(c) is True and not b.note.text()


def test_host_wifi_is_staged_as_files_and_the_config_holds_paths(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_CACHE_HOME", str(tmp_path))
    def fake(argv, **kw):
        a = " ".join(argv); out = ""
        if "--active" in a: out = "Cafe:802-11-wireless\n"
        elif "802-11-wireless.ssid" in a: out = "802-11-wireless.ssid:Cafe\n802-11-wireless-security.key-mgmt:wpa-psk\n"
        elif "-s -g" in a: out = "hostpassphrase\n"
        return subprocess.CompletedProcess(argv, 0, out, "")
    monkeypatch.setattr(node_network.subprocess, "run", fake)
    b = nb.NodeNetworkBox(); b.wifi_source.setCurrentIndex(b.wifi_source.findData("host"))
    c = _cfg()
    assert b.apply(c) is True
    assert c.wifi_ssid == "Cafe" and pathlib.Path(c.wifi_psk_file).read_text() == "hostpassphrase"
    assert oct(pathlib.Path(c.wifi_psk_file).stat().st_mode & 0o777) == "0o600"
    assert "hostpassphrase" not in " ".join(c.to_cli_args())


def test_usb_delivery_gets_a_stage_dir():
    b = nb.NodeNetworkBox(); b.vpn_source.setCurrentIndex(b.vpn_source.findData("file"))
    f = pathlib.Path(os.environ.get("TMPDIR", "/tmp")) / "nnb-vpn.conf"; f.write_text("[Interface]\nPrivateKey=x\n")
    b.vpn_file.setText(str(f)); b.vpn_delivery.setCurrentIndex(b.vpn_delivery.findData("usb"))
    c = _cfg(); assert b.apply(c) is True and c.network_stage_dir and c.vpn_delivery == "usb"


def test_a_saved_wifi_country_survives_the_page_and_a_bad_one_is_refused():
    b = nb.NodeNetworkBox(); c = _cfg(wifi_ssid="Home", wifi_open=True, wifi_country="US")
    b.load(c)
    assert b.apply(c) is True and c.wifi_country == "US" and "--wifi-country" in c.to_cli_args()
    b.wifi_country.setText("1x")
    assert b.apply(c) is False and "two-letter" in b.note.text()


def test_an_onion_needs_a_tor_transport():
    b = nb.NodeNetworkBox(); b.d_onion_text.setText("abc.onion")
    assert b.apply(_cfg(), "lan") is False and "Tor" in b.note.text()
    c = _cfg(); assert b.apply(c, "lan+onion") is True and c.discovery_onion == "abc.onion"
