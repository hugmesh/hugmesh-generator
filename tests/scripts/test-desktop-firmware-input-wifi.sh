#!/usr/bin/env bash
# test-desktop-firmware-input-wifi.sh — hermetic test of the desktop firmware option,
# the "Additional drivers" catalog and the touchpad / Logitech / camera / Wi-Fi kernel+package
# defaults (scripts/_extra-drivers-lib.sh and the six desktop-capable builders).
set -u
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
LIB="${REPO}/scripts/_extra-drivers-lib.sh"
fail=0
ok()  { echo "  PASS $1"; }
bad() { echo "  FAIL $1"; fail=1; }
# shellcheck source=../../scripts/_extra-drivers-lib.sh
source "${LIB}"

echo "=== A. catalog + validation ==="
[ "$(xd_ids | wc -l)" -ge 8 ] && ok "catalog has >= 8 driver sets" || bad "catalog too small"
xd_validate "bt-uart, wifi-usb-legacy;camera-mipi" 2>/dev/null && ok "valid list accepted (comma/space/semicolon)" || bad "valid list rejected"
xd_validate "bt-uart,nope" 2>/dev/null && bad "unknown id accepted" || ok "unknown id rejected"
[ -z "$(xd_ids | grep -vE '^[a-z0-9-]+$')" ] && ok "ids are plain slugs" || bad "id with odd characters"
for id in $(xd_ids); do
  [ -n "$(xd_describe "${id}")" ] || bad "no description for ${id}"
  [ -n "$(xd_symbols "${id}")" ] || bad "no kernel symbols for ${id}"
done; ok "every id has a description and symbols"
[ "$(xd_normalize 'wifi-sdio bt-uart,wifi-sdio')" = "bt-uart,wifi-sdio" ] && ok "normalize sorts + dedups" || bad "normalize"
xd_kernel_fragment config bt-uart | grep -qx 'module CONFIG_BT_HCIUART' && ok "scripts/config dialect" || bad "config dialect"
xd_kernel_fragment kconfig bt-uart | grep -qx 'CONFIG_BT_HCIUART=m' && ok "merge_config dialect" || bad "kconfig dialect"
# A bool Kconfig symbol can't be 'm': Kconfig printed "symbol value 'm' invalid" and kept
# the default (OFF for BT_HCIUART_BCM, the LOGI*_FF set, ...). Every bool in the catalog
# and the default set must come out as enable / =y, in both dialects.
BOOLS="BRCMFMAC_SDIO BRCMFMAC_PCIE BRCMFMAC_USB BT_HCIUART_H4 BT_HCIUART_BCSP BT_HCIUART_BCM
BT_HCIUART_QCA BT_HCIUART_RTL BT_HCIUART_MRVL LOGITECH_FF LOGIRUMBLEPAD2_FF LOGIG940_FF
LOGIWHEELS_FF MOUSE_PS2_ALPS MOUSE_PS2_CYPRESS MOUSE_PS2_FOCALTECH MOUSE_PS2_TRACKPOINT
MOUSE_PS2_LIFEBOOK MOUSE_PS2_VMMOUSE RMI4_F11 RMI4_F12 RMI4_F30"
ALLX="$(xd_ids | paste -sd, -)"
frag_c="$( xd_kernel_fragment config "${ALLX}"; xd_default_fragment config )"
frag_k="$( xd_kernel_fragment kconfig "${ALLX}"; xd_default_fragment kconfig )"
for s in ${BOOLS}; do
  printf '%s\n' "${frag_c}" | grep -qx "module CONFIG_${s}" && bad "bool ${s} emitted as module"
  printf '%s\n' "${frag_k}" | grep -qx "CONFIG_${s}=m" && bad "bool ${s} emitted as =m"
  printf '%s\n%s\n' "${frag_c}" "${frag_k}" | grep -qxE "enable CONFIG_${s}|CONFIG_${s}=y" || bad "bool ${s} not emitted"
done; ok "every bool symbol is enable / =y, never m"
xd_packages camera-mipi | grep -qx 'media-libs/libcamera' && ok "camera-mipi adds libcamera" || bad "camera-mipi packages"

echo "=== B. xd_apply_packages ==="
A=(a sys-kernel/linux-firmware b)
xd_apply_packages A true true "" 2>/dev/null
[ "${A[*]}" = "a sys-kernel/linux-firmware b" ] && ok "firmware kept (default)" || bad "firmware not kept: ${A[*]}"
A=(a b)
xd_apply_packages A true true "" 2>/dev/null
[ "${A[*]}" = "a b sys-kernel/linux-firmware" ] && ok "firmware added when absent" || bad "firmware not added: ${A[*]}"
A=(a sys-kernel/linux-firmware b sys-kernel/linux-firmware)
xd_apply_packages A true false "" 2>/dev/null
[ "${A[*]}" = "a b" ] && ok "--no-linux-firmware strips every copy" || bad "firmware not stripped: ${A[*]}"
A=(a sys-kernel/linux-firmware)
xd_apply_packages A false false "camera-mipi" 2>/dev/null
[ "${A[*]}" = "a sys-kernel/linux-firmware" ] && ok "non-desktop role untouched" || bad "node role modified: ${A[*]}"
A=(a)
xd_apply_packages A true true "camera-mipi,logitech-extra" 2>/dev/null
case " ${A[*]} " in *" media-libs/libcamera "*) c1=1 ;; *) c1=0 ;; esac
case " ${A[*]} " in *" app-misc/solaar "*) c2=1 ;; *) c2=0 ;; esac
[ "${c1}${c2}" = 11 ] && ok "extra-driver userland added" || bad "extra-driver userland missing: ${A[*]}"

echo "=== C. x86 desktop kernel fragment covers the default hardware ==="
# Symbols that are ARM/platform specific or implied by another option on x86.
EXEMPT=" BT_HCIUART BT_HCIUART_BCM HID I2C_HID_OF MEDIA_PLATFORM_SUPPORT "
for s in $(xd_default_symbols); do
  case "${EXEMPT}" in *" ${s} "*) continue ;; esac
  grep -qE "^(enable|module) CONFIG_${s}\$" "${REPO}/specs-x86/kernel/desktop.config" || bad "specs-x86 desktop.config lacks CONFIG_${s}"
done; ok "every default symbol is in specs-x86/kernel/desktop.config"
for s in MOUSE_PS2_SYNAPTICS I2C_HID_ACPI HID_MULTITOUCH HID_LOGITECH_DJ HID_LOGITECH_HIDPP USB_VIDEO_CLASS INTEL_ISH_HID RTW89_8852AE IWLMLD ATH12K BRCMFMAC_USB; do
  grep -qE "^enable CONFIG_${s}\$" "${REPO}/specs-x86/kernel/desktop.config" && : || bad "x86 desktop.config lacks CONFIG_${s}"
done; ok "touchpad / Logitech / camera / Wi-Fi anchors present"
grep -q '^CONFIG_USB_VIDEO_CLASS$' "${REPO}/specs-x86/kernel/keep-as-module.list" && ok "UVC stays a module under --kernel-builtin" || bad "keep-as-module lacks UVC"
# MediaTek mt76: the core (mt76/trace.h) and the USB layer (mt76/usb_trace.h) both declare
# the dev_reg_evt tracepoint class. Built into vmlinux together, the BTF link fails on
# Linux 7.x ("resolve_btfids: unresolved symbol __bpf_trace_dev_reg_evt", fatal under
# CONFIG_WERROR). Every mt76 driver must be a module, in the default build and under
# --kernel-builtin.
MT76_DRIVERS="MT76x0E MT76x2E MT76x2U MT7615E MT7915E MT7921E MT7921U MT7925E MT7925U MT7996E"
for s in ${MT76_DRIVERS}; do
  grep -qx "module CONFIG_${s}" "${REPO}/specs-x86/kernel/desktop.config" || bad "x86 desktop.config: CONFIG_${s} is not 'module'"
  grep -qx "CONFIG_${s}" "${REPO}/specs-x86/kernel/keep-as-module.list" || bad "keep-as-module.list lacks CONFIG_${s}"
done
grep -E '^enable CONFIG_MT(76|79)' "${REPO}/specs-x86/kernel"/*.config && bad "an mt76 driver is built in (enable) in an x86 fragment"
ok "every mt76 driver stays a module (dev_reg_evt BTF clash)"

echo "=== D. x86 userland ==="
for a in sys-kernel/linux-firmware net-wireless/wireless-regdb net-wireless/iw net-wireless/bluez; do
  grep -qx "${a}" "${REPO}/specs-x86/portage/packages-desktop.list" && ok "packages-desktop.list: ${a}" || bad "packages-desktop.list lacks ${a}"
done
grep -q 'MatchIsTouchpad' "${REPO}/build-x86-host-stage4.sh" && grep -q '"Tapping" "on"' "${REPO}/build-x86-host-stage4.sh" && ok "x86 writes the libinput touchpad defaults" || bad "no touchpad xorg conf"
grep -qx 'app-misc/solaar ~amd64' "${REPO}/specs-x86/portage/package.accept_keywords/extra-drivers" && ok "solaar keyworded" || bad "solaar keyword"

echo "=== E. every desktop-capable builder wires the option ==="
for f in build-x86-host-stage4.sh build-rpi5-stage4.sh build-frite-stage4.sh build-jetson-stage4.sh build-orangepi5-stage4.sh build-orangepi4-lts-stage4.sh; do
  p="${REPO}/${f}"
  if grep -q 'source .*_extra-drivers-lib.sh' "${p}" \
     && grep -q -- '--linux-firmware|--no-linux-firmware)' "${p}" \
     && grep -q -- '--extra-drivers)' "${p}" \
     && grep -q '^LINUX_FIRMWARE=true' "${p}" \
     && grep -q 'xd_validate' "${p}"; then ok "${f}: parser + default + validation"; else bad "${f}: parser/default/validation"; fi
  case "${f}" in
    build-x86-host-stage4.sh) grep -q 'xd_kernel_fragment config' "${p}" && grep -q 'LINUX_FIRMWARE}; then' "${p}" && ok "${f}: kernel fragment + firmware gate" || bad "${f}: kernel/firmware" ;;
    *) grep -q 'xd_apply_packages STAGE4_PACKAGES' "${p}" && grep -q 'xd_default_fragment' "${p}" && ok "${f}: package adjust + default kernel fragment" || bad "${f}: package/kernel hook" ;;
  esac
  bash -n "${p}" || bad "${f}: syntax"
done
# frite is desktop-only; the others gate on ROLE_CLIENT.
grep -q 'xd_apply_packages STAGE4_PACKAGES true' "${REPO}/build-frite-stage4.sh" && ok "frite: always a desktop" || bad "frite desktop arg"
for f in build-rpi5-stage4.sh build-jetson-stage4.sh build-orangepi5-stage4.sh build-orangepi4-lts-stage4.sh; do
  grep -q 'xd_apply_packages STAGE4_PACKAGES ${ROLE_CLIENT}' "${REPO}/${f}" && ok "${f}: gated on ROLE_CLIENT" || bad "${f}: not gated on ROLE_CLIENT"
done
echo "=== Z. raspberrypi-wifi-ucode is dropped when linux-firmware is wanted (soft block) ==="
_pk=(sys-firmware/raspberrypi-wifi-ucode x11-misc/pcmanfm)
xd_apply_packages _pk true true "" >/dev/null 2>&1
case " ${_pk[*]} " in *raspberrypi-wifi-ucode*) bad "ucode kept with firmware on";; *) ok "ucode dropped with firmware on";; esac
_pk=(sys-firmware/raspberrypi-wifi-ucode x11-misc/pcmanfm)
xd_apply_packages _pk true false "" >/dev/null 2>&1
case " ${_pk[*]} " in *raspberrypi-wifi-ucode*) ok "ucode kept with --no-linux-firmware";; *) bad "ucode dropped with firmware off";; esac
[ "${fail}" = 0 ] && echo "ALL PASS" || { echo "FAILED"; exit 1; }
