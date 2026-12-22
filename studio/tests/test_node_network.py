"""Per-node network options: host Wi-Fi/VPN read, staging into mode-600 files, validation. No real nmcli."""
from __future__ import annotations

import subprocess
import sys
import pathlib

import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
from hugmesh_studio.core import node_network as nn   # noqa: E402

PSK = " s3cret:pass\\phrase"      # a leading space, ':' and '\\': all legal in a passphrase


def fake(argv, **kw):
    a = " ".join(argv)
    out, rc = "", 0
    if "connection show --active" in a:
        out = "Home\\:Net:802-11-wireless\nwg-home:wireguard\ncorp:vpn\nlo:loopback\n"
    elif "802-11-wireless.ssid" in a:
        out = "802-11-wireless.ssid:Home\\:Net\n802-11-wireless-security.key-mgmt:wpa-psk\n"
    elif "-s -g 802-11-wireless-security.psk" in a:      # nmcli -g escapes unless told -e no
        out = (PSK if "-e no" in a else PSK.replace("\\", "\\\\").replace(":", "\\:")) + "\n"
    elif "connection export" in a:
        out, rc = ("client\nremote vpn.example.org 1194\n", 0) if a.endswith(" corp") else ("", 2)
    else:
        rc = 1
    return subprocess.CompletedProcess(argv, rc, out, "")


def test_host_wifi_and_vpn_are_read_without_the_secret():
    w = nn.host_wifi(fake)
    assert w["ssid"] == "Home:Net" and w["security"] == "wpa-psk" and "psk" not in str(w).lower().replace("wpa-psk", "")
    assert nn.host_vpn(fake) == {"name": "corp", "type": "vpn"}


def test_stage_host_wifi_and_vpn_writes_600_files_and_returns_no_secret(tmp_path):
    n = nn.NodeNetwork(wifi_source="host", vpn_source="host", wifi_delivery="usb", discovery=("mdns", "addr"),
                       discovery_addr="10.0.0.5:7443")
    w = n.stage(tmp_path, runner=fake)
    assert w == {"wifi": "usb", "vpn": "bake", "discovery": "bake"}
    assert PSK not in str(w)
    for f in ("wifi.conf", "wifi.psk", "vpn.conf", "discovery.conf"):
        assert (tmp_path / f).stat().st_mode & 0o777 == 0o600
    assert (tmp_path / "wifi.psk").read_text() == PSK
    assert "SSID=Home:Net" in (tmp_path / "wifi.conf").read_text()
    assert "DISCOVERY_METHODS=mdns,addr" in (tmp_path / "discovery.conf").read_text()


def test_manual_wifi_reads_the_passphrase_from_a_file(tmp_path):
    pf = tmp_path / "p"; pf.write_text("another-passphrase\n")
    n = nn.NodeNetwork(wifi_source="manual", wifi_ssid="Lab", wifi_psk_file=str(pf), wifi_hidden=True)
    n.stage(tmp_path / "o")
    assert (tmp_path / "o" / "wifi.psk").read_text() == "another-passphrase"
    assert "HIDDEN=1" in (tmp_path / "o" / "wifi.conf").read_text()


def test_none_writes_only_discovery(tmp_path):
    assert nn.NodeNetwork().stage(tmp_path) == {"discovery": "bake"}
    assert not (tmp_path / "wifi.conf").exists() and not (tmp_path / "vpn.conf").exists()


def test_open_wifi_has_no_psk(tmp_path):
    nn.NodeNetwork(wifi_source="manual", wifi_ssid="Cafe", wifi_security="open").stage(tmp_path)
    assert not (tmp_path / "wifi.psk").exists() and "PSK_FILE" not in (tmp_path / "wifi.conf").read_text()


@pytest.mark.parametrize("kw", [
    {"wifi_source": "manual", "wifi_ssid": ""},
    {"wifi_source": "manual", "wifi_ssid": "bad\nname", "wifi_psk_file": "x"},
    {"wifi_source": "manual", "wifi_ssid": "ok"},                    # protected, no passphrase file
    {"transport": "carrier-pigeon"}, {"discovery": ("dns",)}, {"discovery": ()},
    {"vpn_source": "file"}, {"wifi_delivery": "email"},
])
def test_bad_options_are_refused(kw, tmp_path):
    with pytest.raises(nn.NetworkError):
        nn.NodeNetwork(**kw).stage(tmp_path)


def test_no_host_wifi_is_a_clear_error(tmp_path):
    empty = lambda argv, **k: subprocess.CompletedProcess(argv, 0, "", "")
    with pytest.raises(nn.NetworkError, match="not connected"):
        nn.NodeNetwork(wifi_source="host").stage(tmp_path, runner=empty)
    assert nn.host_wifi(empty) is None and nn.host_vpn(empty) is None


def test_a_host_wireguard_is_refused_with_what_to_do(tmp_path):
    """`nmcli connection export` takes VPN-plugin connections only ("the connection is not VPN")."""
    def f(argv, **k):
        a = " ".join(argv)
        assert "export" not in a
        out = "wg0:wireguard\n" if "--active" in a else ""
        return subprocess.CompletedProcess(argv, 0, out, "")
    with pytest.raises(nn.NetworkError, match="WireGuard.*config file"):
        nn.NodeNetwork(vpn_source="host").stage(tmp_path, runner=f)


def test_tui_commands(tmp_path, monkeypatch):
    from hugmesh_studio.tui import network_step as ns
    monkeypatch.setenv("XDG_CACHE_HOME", str(tmp_path))
    c = type("C", (), dict(platform="x86", wifi_ssid="", wifi_psk_file="", wifi_open=False, wifi_hidden=False,
                           wifi_country="", wifi_delivery="", vpn_conf_file="", vpn_delivery="",
                           discovery_methods="", discovery_addr="", discovery_onion="", network_stage_dir=""))()
    assert ns.node_network_feed(c, "wifi Home file /k/psk hidden") == "wifi -> Home"
    assert (c.wifi_ssid, c.wifi_psk_file, c.wifi_hidden) == ("Home", "/k/psk", True)
    assert ns.node_network_feed(c, "wifi Cafe open") == "wifi -> Cafe" and c.wifi_open and not c.wifi_psk_file
    assert "takes" in ns.node_network_feed(c, "wifi Home")
    assert ns.node_network_feed(c, "discovery mdns,addr") == "discovery -> mdns,addr" and c.discovery_methods == "mdns,addr"
    assert "takes a list" in ns.node_network_feed(c, "discovery dns")
    assert ns.node_network_feed(c, "pki-onion abc.onion") and c.discovery_onion == "abc.onion"
    assert "NAME.onion" in ns.node_network_feed(c, "pki-onion abc.com")
    assert ns.node_network_feed(c, "deliver wifi usb").startswith("wifi delivered on the KEYS") and c.network_stage_dir
    assert ns.node_network_feed(c, "wifi -") == "wifi cleared" and not c.wifi_ssid
    c.platform = "frite"
    assert ns.node_network_feed(c, "wifi Home open") is None
    assert ns.node_network_feed(c, "bogus") is None


def test_an_onion_without_a_tor_transport_is_refused(tmp_path):
    with pytest.raises(nn.NetworkError, match="Tor"):
        nn.NodeNetwork(discovery_onion="abc.onion").stage(tmp_path)
    nn.NodeNetwork(discovery_onion="abc.onion", transport="lan+onion").stage(tmp_path)
