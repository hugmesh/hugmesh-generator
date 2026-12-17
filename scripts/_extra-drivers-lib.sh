#!/usr/bin/env bash
# _extra-drivers-lib.sh — the "Additional drivers" catalog shared by every desktop-capable
# builder (x86, rpi5, frite, jetson, orangepi5, orangepi4-lts) and read by the Studio
# (studio/hugmesh_studio/core/extra_drivers.py mirrors the ids; a test pins the two).
#
# WHY: the desktop kernels already carry the common Wi-Fi / Bluetooth / camera / input
# families (see specs-*/kernel/desktop.config). Everything else a person's hardware might
# need — older or rarer radios, USB/SDIO Wi-Fi, UART Bluetooth, MIPI cameras, extra
# touchpad and Logitech bits — is listed here and switched on per image with
#   --extra-drivers wifi-usb-legacy,bt-uart,camera-mipi
# Every id expands to (a) kernel symbols built as modules and (b) optional packages.
# Firmware for all of them comes from sys-kernel/linux-firmware (--linux-firmware, on by
# default for desktop builds).
#
# API (all pure; no side effects):
#   xd_ids                         one id per line
#   xd_describe ID                 one-line description
#   xd_validate LIST               rc 0 when every comma/space separated id is known; prints
#                                  the unknown ones to stderr otherwise
#   xd_symbols LIST                the CONFIG_ symbols (no prefix) of the listed ids, sorted -u
#   xd_kernel_fragment FORMAT LIST FORMAT = config (scripts/config actions: "module CONFIG_X")
#                                  or kconfig (merge_config lines: "CONFIG_X=m"); a bool
#                                  symbol (_XD_BOOL) is "enable" / "=y" instead
#   xd_packages LIST               portage atoms the listed ids add, sorted -u
#   xd_normalize LIST              the canonical sorted-unique comma list (cache keys / banners)

# id|description|symbols (space separated, no CONFIG_ prefix)|packages (space separated)
_XD_CATALOG='
wifi-intel-legacy|Intel Wi-Fi: old 4965/5000/6000-series (iwlegacy/iwldvm) and ipw2x00|IWLEGACY IWL4965 IWL3945 IWLDVM IPW2100 IPW2200|
wifi-atheros-legacy|Atheros: ath5k/ath6kl and USB/SDIO ath9k_htc, carl9170, wil6210 (60 GHz)|ATH5K ATH6KL ATH6KL_USB ATH6KL_SDIO ATH9K_HTC CARL9170 WIL6210|
wifi-usb-legacy|Older USB Wi-Fi sticks: Ralink rt2x00, Realtek rtl818x, ZyDAS, MediaTek mt7601u, Marvell|RT2500USB RT73USB RT2800USB RTL8187 RTL8192CU MT7601U ZD1211RW MWIFIEX MWIFIEX_USB MWIFIEX_PCIE|
wifi-ralink-pci|Ralink/MediaTek rt2x00 PCI/PCIe cards (rt2400..rt2800)|RT2400PCI RT2500PCI RT61PCI RT2800PCI|
wifi-sdio|SDIO-attached Wi-Fi on tablets/embedded boards: brcmfmac SDIO, ath10k SDIO, mwifiex SDIO, wilc1000|BRCMFMAC_SDIO ATH10K_SDIO MWIFIEX_SDIO WILC1000_SDIO MMC_SDHCI MMC_SDHCI_PCI|
wifi-ti-wlcore|Texas Instruments WiLink (wl12xx/wl18xx) embedded radios|WL12XX WL18XX WLCORE_SDIO|
bt-uart|UART/serial Bluetooth (Broadcom, Qualcomm, Intel, Realtek over H4/H5/BCSP) and SDIO Bluetooth|BT_HCIUART BT_HCIUART_H4 BT_HCIUART_BCSP BT_HCIUART_BCM BT_HCIUART_QCA BT_HCIUART_RTL BT_HCIUART_MRVL BT_HCIBTSDIO BT_HCIBCM203X BT_HCIBPA10X|
camera-mipi|MIPI/CSI laptop cameras: Intel IPU6 (+IPU bridge) and common sensors, libcamera userland|VIDEO_INTEL_IPU6 IPU_BRIDGE VIDEO_OV01A10 VIDEO_OV02C10 VIDEO_OV2740 VIDEO_OV5675 VIDEO_OV8856 VIDEO_HI556 VIDEO_IMX258 VIDEO_IMX319 VIDEO_IMX355 VIDEO_GC0308 INTEL_SKL_INT3472 V4L2_FWNODE|media-libs/libcamera
camera-usb-legacy|Older USB webcams: the gspca family and pwc|USB_GSPCA USB_PWC USB_ZR364XX USB_STKWEBCAM|
touchpad-extra|Vendor touchpads beyond the default set: ALPS, Cypress, Focaltech, Elan SMBus, Trackpoint, Apple/Magic Trackpad, Wacom|MOUSE_PS2_ALPS MOUSE_PS2_CYPRESS MOUSE_PS2_FOCALTECH MOUSE_PS2_TRACKPOINT MOUSE_PS2_LIFEBOOK MOUSE_PS2_VMMOUSE MOUSE_APPLETOUCH MOUSE_BCM5974 HID_APPLE HID_MAGICMOUSE HID_WACOM|
logitech-extra|Logitech force-feedback wheels/pads, G-series lightspeed and Solaar pairing tool|LOGITECH_FF LOGIRUMBLEPAD2_FF LOGIG940_FF LOGIWHEELS_FF INPUT_FF_MEMLESS|app-misc/solaar
'

xd_ids() { printf '%s\n' "${_XD_CATALOG}" | awk -F'|' 'NF>=3 && $1!="" {print $1}'; }

xd_describe() {
    printf '%s\n' "${_XD_CATALOG}" | awk -F'|' -v id="$1" '$1==id {print $2}'
}

_xd_tokens() { printf '%s' "$1" | tr ',;' '  ' | tr -s ' ' '\n' | awk 'NF'; }

xd_validate() {
    local bad="" t known
    known="$(xd_ids)"
    while IFS= read -r t; do
        printf '%s\n' "${known}" | grep -qx -- "${t}" || bad="${bad} ${t}"
    done < <(_xd_tokens "${1:-}")
    if [ -n "${bad}" ]; then
        printf 'unknown extra driver id(s):%s (valid: %s)\n' "${bad}" "$(xd_ids | tr '\n' ' ')" >&2
        return 1
    fi
    return 0
}

_xd_field() { # LIST FIELDNO
    local t
    while IFS= read -r t; do
        printf '%s\n' "${_XD_CATALOG}" | awk -F'|' -v id="${t}" -v f="$2" '$1==id {print $f}'
    done < <(_xd_tokens "$1") | tr ' ' '\n' | awk 'NF' | sort -u
}

xd_symbols()  { _xd_field "${1:-}" 3; }
xd_packages() { _xd_field "${1:-}" 4; }

xd_normalize() { _xd_tokens "${1:-}" | sort -u | paste -sd, -; }

# Symbols in this file whose Kconfig type is BOOL, not tristate. A bool cannot be 'm':
# Kconfig answers "symbol value 'm' invalid for X" and keeps X at its default, which for
# BT_HCIUART_BCM/QCA/RTL/MRVL/BCSP, the LOGI*_FF set and the RMI4 functions is OFF, so the
# driver set was silently missing pieces. These are sub-options of a tristate (the
# BT_HCIUART, HID_LOGITECH, MOUSE_PS2, BRCMFMAC, RMI4_CORE modules): =y means "include
# this part", inside the module when the parent is one. Checked against the 7.3 Kconfig;
# tests/scripts/test-desktop-firmware-input-wifi.sh pins the list.
_XD_BOOL='BRCMFMAC_SDIO BRCMFMAC_PCIE BRCMFMAC_USB
BT_HCIUART_H4 BT_HCIUART_BCSP BT_HCIUART_BCM BT_HCIUART_QCA BT_HCIUART_RTL BT_HCIUART_MRVL
LOGITECH_FF LOGIRUMBLEPAD2_FF LOGIG940_FF LOGIWHEELS_FF
MOUSE_PS2_ALPS MOUSE_PS2_CYPRESS MOUSE_PS2_FOCALTECH MOUSE_PS2_TRACKPOINT MOUSE_PS2_LIFEBOOK
MOUSE_PS2_VMMOUSE RMI4_F11 RMI4_F12 RMI4_F30'

xd_is_bool() { case " $(printf '%s' "${_XD_BOOL}" | tr '\n' ' ') " in *" $1 "*) return 0 ;; esac; return 1; }

# _xd_line FORMAT SYMBOL WANT — one fragment line; WANT is y or m. A bool asked for as m
# is written as y (see _XD_BOOL).
_xd_line() {
    local want="$3"
    [ "${want}" = m ] && xd_is_bool "$2" && want=y
    case "$1:${want}" in
        kconfig:y) printf 'CONFIG_%s=y\n' "$2" ;;
        kconfig:m) printf 'CONFIG_%s=m\n' "$2" ;;
        *:y)       printf 'enable CONFIG_%s\n' "$2" ;;
        *)         printf 'module CONFIG_%s\n' "$2" ;;
    esac
}

xd_kernel_fragment() {
    local fmt="${1:-config}" s
    while IFS= read -r s; do
        _xd_line "${fmt}" "${s}" m
    done < <(xd_symbols "${2:-}")
}

# ── Default desktop hardware set (ARM boards) ─────────────────────────────────────────
# The x86 desktop kernel carries these as static lines in specs-x86/kernel/desktop.config
# (tests/scripts/test-desktop-firmware-input-wifi.sh asserts that file still covers every
# symbol below). The ARM builders merge them from here so one list serves rpi5, frite,
# jetson, orangepi5 and orangepi4-lts: touchpads, Logitech devices, UVC cameras, Wi-Fi and
# Bluetooth families. Symbols a given board's kernel does not have are dropped silently by
# olddefconfig, so the list is safe on every board.
_XD_DEFAULT_Y='HID HIDRAW USB_HIDDEV HID_BATTERY_STRENGTH I2C MEDIA_SUPPORT MEDIA_SUPPORT_FILTER
MEDIA_CAMERA_SUPPORT MEDIA_USB_SUPPORT MEDIA_PLATFORM_SUPPORT MEDIA_CONTROLLER VIDEO_DEV
USB_VIDEO_CLASS_INPUT_EVDEV WLAN RFKILL'
_XD_DEFAULT_M='HID_MULTITOUCH HID_RMI RMI4_CORE RMI4_I2C RMI4_SMB RMI4_F11 RMI4_F12 RMI4_F30 I2C_HID I2C_HID_OF
I2C_HID_ACPI MOUSE_ELAN_I2C MOUSE_SYNAPTICS_I2C HID_LOGITECH HID_LOGITECH_DJ HID_LOGITECH_HIDPP
USB_VIDEO_CLASS CFG80211 MAC80211 IWLWIFI IWLMVM ATH9K ATH10K ATH10K_PCI ATH10K_USB ATH11K ATH11K_PCI ATH12K
MT76x0E MT76x2E MT76x2U MT7615E MT7915E MT7921E MT7921U MT7925E MT7925U RTW88 RTW88_8822BE RTW88_8822CE
RTW88_8723DE RTW88_8821CE RTW88_8822BU RTW88_8822CU RTW88_8821CU RTW88_8723DU RTW89 RTW89_8852AE RTW89_8852BE
RTW89_8852CE RTW89_8922AE RTL8XXXU BRCMFMAC BRCMFMAC_PCIE BRCMFMAC_USB BT BT_HCIBTUSB BT_HCIUART BT_HCIUART_BCM
BT_INTEL BT_RTL BT_QCA BT_MTK BT_BCM'

xd_default_symbols() { printf '%s %s\n' "${_XD_DEFAULT_Y}" "${_XD_DEFAULT_M}" | tr ' ' '\n' | awk 'NF' | sort -u; }

# xd_default_fragment FORMAT — the default set in the builder's fragment dialect.
xd_default_fragment() {
    local fmt="${1:-config}" s
    for s in ${_XD_DEFAULT_Y}; do _xd_line "${fmt}" "${s}" y; done
    for s in ${_XD_DEFAULT_M}; do _xd_line "${fmt}" "${s}" m; done
}

# xd_apply_packages ARRAY_NAME IS_DESKTOP WANT_FIRMWARE EXTRA_LIST — adjust a builder's
# STAGE4_PACKAGES array for a DESKTOP role: put sys-kernel/linux-firmware in (default) or
# take it out (--no-linux-firmware), and add the userland of every extra-driver id.
# Non-desktop roles (IS_DESKTOP != true) are left untouched. Prints one info line.
xd_apply_packages() {
    local -n _xd_arr="$1"
    local is_desktop="$2" want_fw="$3" extra="${4:-}" p keep=() have_fw=false add
    [ "${is_desktop}" = true ] || return 0
    for p in "${_xd_arr[@]}"; do
        # raspberrypi-wifi-ucode soft-blocks linux-firmware (both install brcm/*; measured rpi-desktop
        # 2026-12-11), and linux-firmware carries the same Wi-Fi blobs: drop it when firmware is wanted.
        if [ "${p}" = "sys-firmware/raspberrypi-wifi-ucode" ] && [ "${want_fw}" = true ]; then
            continue
        fi
        if [ "${p}" = "sys-kernel/linux-firmware" ]; then
            [ "${want_fw}" = true ] && ! ${have_fw} && { keep+=("${p}"); have_fw=true; }
            continue
        fi
        keep+=("${p}")
    done
    if [ "${want_fw}" = true ] && ! ${have_fw}; then keep+=("sys-kernel/linux-firmware"); fi
    while IFS= read -r add; do
        [ -n "${add}" ] || continue
        case " ${keep[*]} " in *" ${add} "*) : ;; *) keep+=("${add}") ;; esac
    done < <(xd_packages "${extra}")
    _xd_arr=("${keep[@]}")
    if [ "${want_fw}" = true ]; then
        echo "[extra-drivers] linux-firmware: included (disable with --no-linux-firmware)" >&2
    else
        echo "[extra-drivers] WARNING: linux-firmware EXCLUDED (--no-linux-firmware) — most Wi-Fi/Bluetooth/camera hardware will not initialise" >&2
    fi
    [ -z "${extra}" ] || echo "[extra-drivers] additional drivers: $(xd_normalize "${extra}")" >&2
    return 0
}
