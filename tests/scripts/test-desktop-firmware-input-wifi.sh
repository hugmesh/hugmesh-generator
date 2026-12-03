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
xd_kernel_fragment config bt-uart | grep -qx 'module CONFIG_BT_HCIUART_H4' && ok "scripts/config dialect" || bad "config dialect"
xd_kernel_fragment kconfig bt-uart | grep -qx 'CONFIG_BT_HCIUART_H4=m' && ok "merge_config dialect" || bad "kconfig dialect"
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
for s in MOUSE_PS2_SYNAPTICS I2C_HID_ACPI HID_MULTITOUCH HID_LOGITECH_DJ HID_LOGITECH_HIDPP USB_VIDEO_CLASS INTEL_ISH_HID MT7925E RTW89_8852AE IWLMLD ATH12K BRCMFMAC_USB; do
  grep -qE "^enable CONFIG_${s}\$" "${REPO}/specs-x86/kernel/desktop.config" && : || bad "x86 desktop.config lacks CONFIG_${s}"
done; ok "touchpad / Logitech / camera / Wi-Fi anchors present"
grep -q '^CONFIG_USB_VIDEO_CLASS$' "${REPO}/specs-x86/kernel/keep-as-module.list" && ok "UVC stays a module under --kernel-builtin" || bad "keep-as-module lacks UVC"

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
[ "${fail}" = 0 ] && echo "ALL PASS" || { echo "FAILED"; exit 1; }
