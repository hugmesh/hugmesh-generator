"""The Network page's "This image's Wi-Fi, VPN and PKI discovery" section (core/node_network.py).

Per image: its own Wi-Fi (none | this computer's current Wi-Fi | typed in), delivered baked into the image or
on the KEYS stick; its own VPN (none | this computer's active VPN | a config file); and how it finds the PKI
(mdns, a known address, the onion — in that order, over TLS 1.3 against the mesh CA). Nothing is implied for
other images. Secrets live in mode-600 files in a private stage directory; the fields hold PATHS only.
Errors are shown inline in the box, never a dialog.
"""
from __future__ import annotations

import os
import re
import time
from pathlib import Path

from ..qt import QtWidgets
from ...core import node_network
from ._widgets import _file_picker, _row


def _stage_root() -> Path:
    base = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
    p = Path(base) / "hugmesh-studio" / "node-network"
    p.mkdir(parents=True, exist_ok=True)
    os.chmod(p, 0o700)
    return p


class NodeNetworkBox(QtWidgets.QWidget):
    def __init__(self, parent=None):
        super().__init__(parent)
        lay = QtWidgets.QVBoxLayout(self)
        intro = QtWidgets.QLabel(
            "This image's own network: its Wi-Fi, its VPN, and how it finds the PKI node. "
            "Leave a part off and the image has none of it.")
        intro.setWordWrap(True)
        lay.addWidget(intro)

        self.wifi_source = QtWidgets.QComboBox()
        for value, label in (("none", "No Wi-Fi configured"),
                             ("host", "Use this computer's current Wi-Fi"),
                             ("manual", "Type a network name and passphrase file")):
            self.wifi_source.addItem(label, value)
        lay.addWidget(_row("Wi-Fi", self.wifi_source))
        self.wifi_ssid = QtWidgets.QLineEdit()
        self.wifi_ssid.setPlaceholderText("network name")
        lay.addWidget(_row("  Network name", self.wifi_ssid))
        self.wifi_psk = QtWidgets.QLineEdit()
        self.wifi_psk.setPlaceholderText("a file holding the passphrase (8-63 characters)")
        lay.addWidget(_row("  Passphrase file", self._with_picker(self.wifi_psk, "Wi-Fi passphrase file")))
        self.wifi_country = QtWidgets.QLineEdit()
        self.wifi_country.setPlaceholderText("two letters, e.g. US (optional: the radio's region)")
        self.wifi_country.setMaxLength(2)
        lay.addWidget(_row("  Country", self.wifi_country))
        flags = QtWidgets.QHBoxLayout()
        self.wifi_open = QtWidgets.QCheckBox("Open network (no passphrase)")
        self.wifi_hidden = QtWidgets.QCheckBox("Hidden network")
        flags.addWidget(self.wifi_open); flags.addWidget(self.wifi_hidden); flags.addStretch(1)
        fw = QtWidgets.QWidget(); fw.setLayout(flags); flags.setContentsMargins(0, 0, 0, 0)
        lay.addWidget(_row("  Options", fw))
        self.wifi_delivery = self._delivery("Where the Wi-Fi secret goes")
        lay.addWidget(_row("  Delivered", self.wifi_delivery))

        self.vpn_source = QtWidgets.QComboBox()
        for value, label in (("none", "No VPN on this image"),
                             ("host", "Use this computer's active VPN (OpenVPN)"),
                             ("file", "A VPN config file")):
            self.vpn_source.addItem(label, value)
        lay.addWidget(_row("VPN", self.vpn_source))
        self.vpn_file = QtWidgets.QLineEdit()
        self.vpn_file.setPlaceholderText("WireGuard (.conf) or OpenVPN (.ovpn) file")
        lay.addWidget(_row("  VPN file", self._with_picker(self.vpn_file, "VPN config", "VPN (*.conf *.ovpn)")))
        self.vpn_delivery = self._delivery("Where the VPN config goes")
        lay.addWidget(_row("  Delivered", self.vpn_delivery))

        self.d_mdns = QtWidgets.QCheckBox("Find it on the local network (mDNS)")
        self.d_addr = QtWidgets.QCheckBox("Dial a known address")
        self.d_onion = QtWidgets.QCheckBox("Through its Tor onion")
        for c in (self.d_mdns, self.d_addr, self.d_onion):
            c.setChecked(True)
            lay.addWidget(c)
        self.d_addr_text = QtWidgets.QLineEdit()
        self.d_addr_text.setPlaceholderText("host or IP, optionally :port")
        lay.addWidget(_row("  PKI address", self.d_addr_text))
        self.d_onion_text = QtWidgets.QLineEdit()
        self.d_onion_text.setPlaceholderText("something.onion")
        lay.addWidget(_row("  PKI onion", self.d_onion_text))
        self.note = QtWidgets.QLabel("")
        self.note.setObjectName("node_network_note")
        self.note.setWordWrap(True)
        self.note.setStyleSheet("color: #b00020;")
        self.note.setVisible(False)
        lay.addWidget(self.note)
        for w in (self.wifi_source, self.vpn_source):
            w.currentIndexChanged.connect(self._sync)
        self.wifi_open.toggled.connect(self._sync)
        self._sync()

    def _delivery(self, tip):
        c = QtWidgets.QComboBox()
        c.addItem("Baked into the image", "bake")
        c.addItem("On the KEYS stick", "usb")
        c.setToolTip(tip + ". Both work, per device; a baked secret sits in the image file.")
        return c

    def _with_picker(self, edit, caption, flt="All files (*)"):
        w = QtWidgets.QWidget(); h = QtWidgets.QHBoxLayout(w); h.setContentsMargins(0, 0, 0, 0)
        h.addWidget(edit, 1); h.addWidget(_file_picker(self, edit, caption, flt))
        return w

    def _sync(self, *_):
        wifi = self.wifi_source.currentData()
        manual = wifi == "manual"
        self.wifi_ssid.setEnabled(manual)
        self.wifi_psk.setEnabled(manual and not self.wifi_open.isChecked())
        self.wifi_open.setEnabled(manual); self.wifi_hidden.setEnabled(wifi != "none")
        self.wifi_delivery.setEnabled(wifi != "none"); self.wifi_country.setEnabled(wifi != "none")
        self.vpn_file.setEnabled(self.vpn_source.currentData() == "file")
        self.vpn_delivery.setEnabled(self.vpn_source.currentData() != "none")

    # ── config <-> widgets ──────────────────────────────────────────────────────────
    def load(self, c) -> None:
        self.wifi_source.setCurrentIndex(max(self.wifi_source.findData(
            "manual" if c.wifi_ssid else "none"), 0))
        self.wifi_ssid.setText(c.wifi_ssid); self.wifi_psk.setText(c.wifi_psk_file)
        self.wifi_country.setText(c.wifi_country)
        self.wifi_open.setChecked(bool(c.wifi_open)); self.wifi_hidden.setChecked(bool(c.wifi_hidden))
        self.wifi_delivery.setCurrentIndex(max(self.wifi_delivery.findData(c.wifi_delivery or "bake"), 0))
        self.vpn_source.setCurrentIndex(max(self.vpn_source.findData("file" if c.vpn_conf_file else "none"), 0))
        self.vpn_file.setText(c.vpn_conf_file)
        self.vpn_delivery.setCurrentIndex(max(self.vpn_delivery.findData(c.vpn_delivery or "bake"), 0))
        m = set((c.discovery_methods or "mdns,addr,onion").split(","))
        self.d_mdns.setChecked("mdns" in m); self.d_addr.setChecked("addr" in m); self.d_onion.setChecked("onion" in m)
        self.d_addr_text.setText(c.discovery_addr); self.d_onion_text.setText(c.discovery_onion)
        self.note.setVisible(False)
        self._sync()

    def _stage_host(self, kind: str) -> str:
        """Export this computer's Wi-Fi/VPN into a private stage dir; returns the new path or raises."""
        d = _stage_root() / time.strftime("%Y%m%d-%H%M%S")
        d.mkdir(mode=0o700)
        n = node_network.NodeNetwork(wifi_source="host" if kind == "wifi" else "none",
                                     vpn_source="host" if kind == "vpn" else "none")
        n.stage(d)
        return str(d)

    def apply(self, c, transport: str = "") -> bool:
        """Write the choices into ``c``. False (with the reason shown inline) when one cannot be used."""
        self.note.setVisible(False)
        try:
            wifi, vpn = self.wifi_source.currentData(), self.vpn_source.currentData()
            c.wifi_ssid = c.wifi_psk_file = c.wifi_country = c.vpn_conf_file = ""
            c.wifi_open = c.wifi_hidden = False
            cc = self.wifi_country.text().strip().upper()
            if wifi != "none" and cc:
                if not re.fullmatch(r"[A-Z]{2}", cc):
                    raise node_network.NetworkError("the Wi-Fi country is a two-letter code, such as US")
                c.wifi_country = cc
            if wifi == "host":
                d = self._stage_host("wifi")
                conf = dict(l.split("=", 1) for l in (Path(d) / "wifi.conf").read_text().splitlines() if "=" in l)
                c.wifi_ssid = conf["SSID"]; c.wifi_open = conf["SECURITY"] == "open"
                c.wifi_psk_file = "" if c.wifi_open else str(Path(d) / "wifi.psk")
                c.wifi_hidden = self.wifi_hidden.isChecked()
            elif wifi == "manual":
                c.wifi_ssid = self.wifi_ssid.text().strip(); c.wifi_open = self.wifi_open.isChecked()
                c.wifi_psk_file = "" if c.wifi_open else self.wifi_psk.text().strip()
                c.wifi_hidden = self.wifi_hidden.isChecked()
            if vpn == "host":
                d = self._stage_host("vpn"); c.vpn_conf_file = str(Path(d) / "vpn.conf")
            elif vpn == "file":
                c.vpn_conf_file = self.vpn_file.text().strip()
            c.wifi_delivery = "" if wifi == "none" or self.wifi_delivery.currentData() == "bake" \
                else self.wifi_delivery.currentData()
            c.vpn_delivery = "" if vpn == "none" or self.vpn_delivery.currentData() == "bake" \
                else self.vpn_delivery.currentData()
            picked = [k for k, w in (("mdns", self.d_mdns), ("addr", self.d_addr), ("onion", self.d_onion)) if w.isChecked()]
            if not picked:
                raise node_network.NetworkError("pick at least one way to find the PKI")
            c.discovery_methods = "" if len(picked) == 3 else ",".join(picked)
            c.discovery_addr = self.d_addr_text.text().strip() if self.d_addr.isChecked() else ""
            c.discovery_onion = self.d_onion_text.text().strip() if self.d_onion.isChecked() else ""
            if c.discovery_onion and (transport or c.mesh_control_transport or "lan") == "lan":
                raise node_network.NetworkError(node_network.ONION_NEEDS_TOR)
            if "usb" in (c.wifi_delivery, c.vpn_delivery) and not c.network_stage_dir:
                d = _stage_root() / ("usb-" + time.strftime("%Y%m%d-%H%M%S"))
                d.mkdir(mode=0o700); c.network_stage_dir = str(d)
            c.validate_node_network()
        except (node_network.NetworkError, KeyError, OSError, ValueError, Exception) as e:   # noqa: BLE001
            self.note.setText(str(e)); self.note.setVisible(True)
            return False
        return True
