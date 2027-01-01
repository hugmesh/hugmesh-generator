#!/usr/bin/env bash
# test-glib-utils-preseed.sh — xfce4-session needs gdbus-codegen on the BUILD host.
#
# Incident (2026-12-30, x86-standalone-unaffiliated): xfce-base/xfce4-session-4.20.4-r1
# died at configure with "could not find gdbus-codegen"; dev-util/glib-utils was only
# merged into the target root, never the build host. build-x86-host-stage4.sh now
# pre-seeds it on the host whenever the payload carries an xfce-base atom.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$(cd "${HERE}/../.." && pwd)/build-x86-host-stage4.sh"
P=0; F=0
ok()  { P=$((P+1)); printf '  PASS %s\n' "$1"; }
bad() { F=$((F+1)); printf '  FAIL %s\n' "$1" >&2; }

grep -q '^GLIBUTILS_PRESEED=""' "${SCRIPT}" && ok "GLIBUTILS_PRESEED defaults to empty" || bad "GLIBUTILS_PRESEED default missing"
grep -q '\*" xfce-base/"\*)' "${SCRIPT}" && ok "pre-seed is gated on an xfce-base atom" || bad "xfce-base gate missing"
grep -q 'emerge --oneshot --update --newuse dev-util/gdbus-codegen dev-util/glib-utils' "${SCRIPT}" && ok "pre-seed emerges dev-util/gdbus-codegen (ships the tool) and glib-utils" || bad "gdbus-codegen emerge missing (glib-utils alone does not ship it)"
n_use=$(grep -c '^\${GLIBUTILS_PRESEED}$' "${SCRIPT}")
[ "${n_use}" = 1 ] && ok "pre-seed is expanded exactly once in the chroot script" || bad "GLIBUTILS_PRESEED expanded ${n_use} times (want 1)"
grep -q 'WARN: gdbus-codegen pre-seed failed' "${SCRIPT}" && ok "failure is non-fatal (WARN)" || bad "non-fatal WARN missing"
bash -n "${SCRIPT}" && ok "build-x86-host-stage4.sh parses" || bad "syntax error"

printf '%s passed, %s failed\n' "${P}" "${F}"
[ "${F}" -eq 0 ]
