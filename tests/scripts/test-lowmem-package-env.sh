#!/usr/bin/env bash
# test-lowmem-package-env.sh — memory-hungry packages stay job-capped in the x86 specs.
#
# Incident (2026-12-23): a real thick-image build compiled www-client/firefox at the
# global -j10 on a 32 GB host; a jumbo C++ unit in dom/media/webrtc/jsapi was SIGTERMed
# by the low-memory killer, portage logged "Failed to emerge www-client/firefox" and
# RESUMED the merge, so the image shipped without a browser — silently. qtwebengine and
# llvm/clang already had caps (same failure class, 2026-11-19); firefox had none.
# Pins: (1) every package.env line points at an env file that exists, (2) the heavy
# packages are mapped, (3) each mapped file caps MAKEOPTS to a small -j, and (4) the
# global per-package mapping did not lose the older caps.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
SPEC="${REPO}/specs-x86/portage"
P=0; F=0
ok()  { P=$((P+1)); printf '  PASS %s\n' "$1"; }
bad() { F=$((F+1)); printf '  FAIL %s\n' "$1" >&2; }

echo "-- 1) every package.env mapping resolves to an env file --"
while read -r atom conf _rest; do
    [ -z "${atom}" ] && continue
    case "${atom}" in \#*) continue ;; esac
    if [ -f "${SPEC}/env/${conf}" ]; then ok "${atom} -> ${conf} exists"
    else bad "${atom} -> ${conf} MISSING in specs-x86/portage/env"; fi
done < "${SPEC}/package.env"

echo "-- 2/3) the heavy packages are mapped and capped --"
for pair in "www-client/firefox:firefox-lowmem.conf" \
            "dev-qt/qtwebengine:qtwebengine-lowmem.conf" \
            "llvm-core/llvm:llvm-lowmem.conf" "llvm-core/clang:llvm-lowmem.conf" \
            "dev-qt/qtbase:qtbase-lowmem.conf"; do
    atom="${pair%%:*}"; conf="${pair##*:}"
    if grep -Eq "^${atom}[[:space:]]+${conf}[[:space:]]*\$" "${SPEC}/package.env"; then
        ok "${atom} mapped to ${conf}"
    else bad "${atom} not mapped to ${conf}"; fi
    j="$(sed -n 's/^MAKEOPTS="[^"]*-j\([0-9][0-9]*\).*/\1/p' "${SPEC}/env/${conf}" | head -1)"
    if [ -n "${j}" ] && [ "${j}" -le 4 ]; then ok "${conf} caps MAKEOPTS at -j${j}"
    else bad "${conf} has no MAKEOPTS -j<=4 (got '${j}')"; fi
done

echo "-- 3b) ninja-built heavy packages also cap NINJAOPTS (the ebuild's eninja reads it, not MAKEOPTS) --"
for conf in qtwebengine-lowmem.conf llvm-lowmem.conf qtbase-lowmem.conf; do
    n="$(sed -n 's/^NINJAOPTS="[^"]*-j\([0-9][0-9]*\).*/\1/p' "${SPEC}/env/${conf}" | head -1)"
    if [ -n "${n}" ] && [ "${n}" -le 4 ]; then ok "${conf} caps NINJAOPTS at -j${n}"
    else bad "${conf} has no NINJAOPTS -j<=4 (got '${n}')"; fi
done

echo "-- 4) env files stay key=value only (no bash: it aborts every emerge resolution) --"
if grep -Ev '^[[:space:]]*(#|$|[A-Z_]+=)' "${SPEC}/env/firefox-lowmem.conf" | grep -q .; then
    bad "firefox-lowmem.conf has a non key=value line"
else ok "firefox-lowmem.conf is key=value only"; fi

printf '%s passed, %s failed\n' "${P}" "${F}"
[ "${F}" -eq 0 ]
