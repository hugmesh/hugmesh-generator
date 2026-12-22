"""Per-node network options: Wi-Fi, VPN, how the node syncs, and how it finds the PKI.

Qt-free; the GUI, TUI and CLI share these words. Each node (a thin or thick desktop, any node role,
real or emulated) carries its own :class:`NodeNetwork`:

* Wi-Fi: none | this computer's current Wi-Fi | typed in. Delivered BAKED into the image
  (``/etc/hugmesh/network``) or on the KEYS stick (``network/``) — both are supported, per device.
* VPN: none | this computer's active OpenVPN connection | a config file (WireGuard or OpenVPN). One device or none, never implied for all.
* Control transport: lan | lan+onion | onion (``core/mesh_control.py``): LAN only, LAN then Tor, Tor only.
* PKI discovery methods, in order: mdns, addr, onion (``hugmesh-pki-discover``), always over TLS 1.3
  against the mesh CA.

Secrets (the Wi-Fi passphrase, a VPN config) are only ever written to mode-600 files in a directory
the caller owns; they are never returned, printed or put on a command line.
"""
from __future__ import annotations

import dataclasses
import os
import re
import subprocess
from pathlib import Path

WIFI_SOURCES = ("none", "host", "manual")
VPN_SOURCES = ("none", "host", "file")
DELIVERY = ("bake", "usb")
TRANSPORTS = ("lan", "lan+onion", "onion")
DISCOVERY = ("mdns", "addr", "onion")

#: The builders refuse the same pair (scripts/_node-network-lib.sh nn_validate).
ONION_NEEDS_TOR = ("finding the PKI through its onion needs Tor on the node: set the mesh control "
                   "transport to LAN then Tor, or Tor only")

_SSID_BAD = re.compile(r"[\x00-\x1f\x7f]")
_NAME_OK = re.compile(r"^[A-Za-z0-9._ -]{1,64}$")


class NetworkError(ValueError):
    """Why an option cannot be used; the text is shown to the operator as is."""


def _run(argv, runner=None) -> str:
    r = (runner or subprocess.run)(argv, capture_output=True, text=True, timeout=20, check=False)
    if r.returncode != 0:
        raise NetworkError(f"{argv[0]} {argv[1] if len(argv) > 1 else ''} failed")
    return r.stdout or ""


def _split(line: str) -> list[str]:
    """nmcli -t escapes ':' and '\\' with a backslash."""
    out, cur, esc = [], "", False
    for ch in line:
        if esc:
            cur += ch; esc = False
        elif ch == "\\":
            esc = True
        elif ch == ":":
            out.append(cur); cur = ""
        else:
            cur += ch
    out.append(cur)
    return out


def _unescape(value: str) -> str:
    """One nmcli -t value: ':' and '\\' come escaped with a backslash."""
    return re.sub(r"\\(.)", r"\1", value)


def _active(kind: str, runner=None) -> list[str]:
    """Names of this computer's ACTIVE connections of nmcli type ``kind`` (e.g. 802-11-wireless)."""
    names = []
    for line in _run(["nmcli", "-t", "-f", "NAME,TYPE", "connection", "show", "--active"], runner).splitlines():
        f = _split(line)
        if len(f) >= 2 and f[1] == kind:
            names.append(f[0])
    return names


def host_wifi(runner=None) -> dict | None:
    """{'name','ssid','security'} of the Wi-Fi this computer is connected to, or None. No secret."""
    try:
        names = _active("802-11-wireless", runner)
    except (NetworkError, OSError, subprocess.SubprocessError):
        return None
    if not names:
        return None
    try:
        raw = _run(["nmcli", "-t", "-f", "802-11-wireless.ssid,802-11-wireless-security.key-mgmt",
                    "connection", "show", names[0]], runner)
    except (NetworkError, OSError, subprocess.SubprocessError):
        return None
    vals = {}
    for line in raw.splitlines():
        k, _, v = line.partition(":")
        vals[k] = _unescape(v)
    ssid = vals.get("802-11-wireless.ssid", "")
    km = vals.get("802-11-wireless-security.key-mgmt", "")
    return {"name": names[0], "ssid": ssid, "security": "wpa-psk" if km in ("wpa-psk", "sae") else
            ("open" if not km else km)}


def host_vpn(runner=None) -> dict | None:
    """{'name','type'} of this computer's active VPN, or None. ``vpn`` (a NetworkManager plugin, such as
    OpenVPN) comes first: it is the only kind nmcli can export."""
    for kind in ("vpn", "wireguard"):
        try:
            names = _active(kind, runner)
        except (NetworkError, OSError, subprocess.SubprocessError):
            return None
        if names:
            return {"name": names[0], "type": kind}
    return None


def _write600(path: Path, data: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(data)
    os.replace(tmp, path)
    os.chmod(path, 0o600)


def stage_host_dir() -> Path:
    """A fresh private (mode 700) directory for secrets exported from this computer."""
    import time
    base = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
    root = Path(base) / "hugmesh-studio" / "node-network"
    root.mkdir(parents=True, exist_ok=True)
    os.chmod(root, 0o700)
    d = root / (time.strftime("%Y%m%d-%H%M%S-") + str(os.getpid()))
    d.mkdir(mode=0o700, exist_ok=True)
    return d


@dataclasses.dataclass
class NodeNetwork:
    wifi_source: str = "none"
    wifi_ssid: str = ""
    wifi_security: str = "wpa-psk"
    wifi_hidden: bool = False
    wifi_country: str = ""
    wifi_psk_file: str = ""          # a file holding the passphrase (manual); read, never echoed
    wifi_delivery: str = "bake"
    vpn_source: str = "none"
    vpn_file: str = ""
    vpn_delivery: str = "bake"
    transport: str = "lan"
    discovery: tuple = ("mdns", "addr", "onion")
    discovery_addr: str = ""
    discovery_onion: str = ""

    def problems(self) -> list[str]:
        p = []
        if self.wifi_source not in WIFI_SOURCES:
            p.append(f"Wi-Fi source must be one of {', '.join(WIFI_SOURCES)}")
        if self.vpn_source not in VPN_SOURCES:
            p.append(f"VPN source must be one of {', '.join(VPN_SOURCES)}")
        for d in (self.wifi_delivery, self.vpn_delivery):
            if d not in DELIVERY:
                p.append("delivery must be bake (in the image) or usb (on the KEYS stick)")
        if self.transport not in TRANSPORTS:
            p.append(f"transport must be one of {', '.join(TRANSPORTS)}")
        if not self.discovery or any(m not in DISCOVERY for m in self.discovery):
            p.append(f"discovery methods must come from {', '.join(DISCOVERY)}")
        if self.wifi_source == "manual":
            if not self.wifi_ssid or _SSID_BAD.search(self.wifi_ssid):
                p.append("a typed Wi-Fi needs a network name without control characters")
            if self.wifi_security == "wpa-psk" and not self.wifi_psk_file:
                p.append("a protected Wi-Fi needs a passphrase file")
        if self.wifi_security not in ("wpa-psk", "open"):
            p.append("Wi-Fi security must be wpa-psk or open")
        if self.vpn_source == "file" and not self.vpn_file:
            p.append("a VPN from a file needs the file")
        if "addr" in self.discovery and self.discovery_addr and not _NAME_OK.match(self.discovery_addr.replace(":", "")):
            p.append("the PKI address must be a host name or IP (optionally :port)")
        if self.discovery_onion and self.transport == "lan":
            p.append(ONION_NEEDS_TOR)
        return p

    def stage(self, out_dir: str | Path, *, runner=None, psk_reader=None) -> dict:
        """Write this node's files (wifi.conf, wifi.psk, vpn.conf, discovery.conf) into ``out_dir``.
        ``out_dir`` becomes the image's /etc/hugmesh/network (bake) or the stick's network/ (usb);
        the caller copies it. Returns {file: delivery} for what was written. Never returns a secret."""
        bad = self.problems()
        if bad:
            raise NetworkError("; ".join(bad))
        out = Path(out_dir)
        written = {}
        if self.wifi_source != "none":
            ssid, sec = self.wifi_ssid, self.wifi_security
            if self.wifi_source == "host":
                hw = host_wifi(runner)
                if not hw:
                    raise NetworkError("this computer is not connected to a Wi-Fi network")
                ssid, sec = hw["ssid"], hw["security"]
                if sec not in ("wpa-psk", "open"):
                    raise NetworkError(f"this computer's Wi-Fi uses {sec}, which a node cannot use here")
                if sec == "wpa-psk":
                    # -e no: with -g nmcli escapes ':' and '\\', which would change the passphrase
                    psk = _run(["nmcli", "-e", "no", "-s", "-g", "802-11-wireless-security.psk", "connection", "show",
                                hw["name"]], runner).strip("\r\n")
                    if not psk:
                        raise NetworkError("could not read this computer's Wi-Fi passphrase "
                                           "(NetworkManager did not hand it over)")
                    _write600(out / "wifi.psk", psk)
            else:
                if sec == "wpa-psk":
                    psk = (psk_reader or (lambda p: Path(p).read_text()))(self.wifi_psk_file).strip("\r\n")
                    _write600(out / "wifi.psk", psk)
            lines = [f"SSID={ssid}", f"SECURITY={sec}", f"HIDDEN={1 if self.wifi_hidden else 0}"]
            if self.wifi_country:
                lines.append(f"COUNTRY={self.wifi_country}")
            if sec == "wpa-psk":
                lines.append("PSK_FILE=wifi.psk")
            _write600(out / "wifi.conf", "\n".join(lines) + "\n")
            written["wifi"] = self.wifi_delivery
        if self.vpn_source != "none":
            if self.vpn_source == "host":
                hv = host_vpn(runner)
                if not hv:
                    raise NetworkError("this computer has no active VPN connection")
                if hv["type"] != "vpn":
                    raise NetworkError("NetworkManager cannot export a WireGuard connection; choose 'a config "
                                       "file' and give the .conf file your VPN provider or administrator gave you")
                data = _run(["nmcli", "-s", "connection", "export", hv["name"]], runner)
            else:
                data = Path(self.vpn_file).read_text()
            if "[Interface]" not in data and "client" not in data and "remote " not in data:
                raise NetworkError("that does not look like a WireGuard or OpenVPN config")
            _write600(out / "vpn.conf", data)
            written["vpn"] = self.vpn_delivery
        dl = ["DISCOVERY_METHODS=" + ",".join(self.discovery)]
        if self.discovery_addr:
            dl.append(f"DISCOVERY_ADDR={self.discovery_addr}")
        if self.discovery_onion:
            dl.append(f"DISCOVERY_ONION={self.discovery_onion}")
        _write600(out / "discovery.conf", "\n".join(dl) + "\n")
        written["discovery"] = "bake"
        return written
