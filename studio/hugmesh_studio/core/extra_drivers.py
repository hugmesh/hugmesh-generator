"""The "Additional drivers" catalog for the Studio's Hardware page.

Mirrors scripts/_extra-drivers-lib.sh (the builders' source of truth); the ids are what
``--extra-drivers`` carries. tests/test_extra_drivers.py pins this table to that file so the
two cannot drift. Firmware for every id comes from sys-kernel/linux-firmware
(``ImageConfig.linux_firmware``, on by default for desktop images)."""
from __future__ import annotations

import re

#: (id, description) — one row per driver set, in the shell catalog's order.
EXTRA_DRIVERS: tuple[tuple[str, str], ...] = (
    ('wifi-intel-legacy', 'Intel Wi-Fi: old 4965/5000/6000-series (iwlegacy/iwldvm) and ipw2x00'),
    ('wifi-atheros-legacy', 'Atheros: ath5k/ath6kl and USB/SDIO ath9k_htc, carl9170, wil6210 (60 GHz)'),
    ('wifi-usb-legacy', 'Older USB Wi-Fi sticks: Ralink rt2x00, Realtek rtl818x, ZyDAS, MediaTek mt7601u, Marvell'),
    ('wifi-ralink-pci', 'Ralink/MediaTek rt2x00 PCI/PCIe cards (rt2400..rt2800)'),
    ('wifi-sdio', 'SDIO-attached Wi-Fi on tablets/embedded boards: brcmfmac SDIO, ath10k SDIO, mwifiex SDIO, wilc1000'),
    ('wifi-ti-wlcore', 'Texas Instruments WiLink (wl12xx/wl18xx) embedded radios'),
    ('bt-uart', 'UART/serial Bluetooth (Broadcom, Qualcomm, Intel, Realtek over H4/H5/BCSP) and SDIO Bluetooth'),
    ('camera-mipi', 'MIPI/CSI laptop cameras: Intel IPU6 (+IPU bridge) and common sensors, libcamera userland'),
    ('camera-usb-legacy', 'Older USB webcams: the gspca family and pwc'),
    ('touchpad-extra', 'Vendor touchpads beyond the default set: ALPS, Cypress, Focaltech, Elan SMBus, Trackpoint, Apple/Magic Trackpad, Wacom'),
    ('logitech-extra', 'Logitech force-feedback wheels/pads, G-series lightspeed and Solaar pairing tool'),
)

EXTRA_DRIVER_IDS: tuple[str, ...] = tuple(i for i, _ in EXTRA_DRIVERS)


def parse_ids(text: str) -> list[str]:
    """Split a comma/space/semicolon list into ids, order kept, duplicates dropped."""
    seen: list[str] = []
    for tok in re.split(r"[,\s;]+", text or ""):
        if tok and tok not in seen:
            seen.append(tok)
    return seen


def unknown_ids(text: str) -> list[str]:
    """Ids in ``text`` the builders would reject."""
    return [i for i in parse_ids(text) if i not in EXTRA_DRIVER_IDS]


def join_ids(ids) -> str:
    """The canonical sorted comma list (matches ``xd_normalize``)."""
    return ",".join(sorted(set(ids)))
