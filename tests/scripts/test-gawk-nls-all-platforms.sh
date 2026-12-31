#!/usr/bin/env bash
# test-gawk-nls-all-platforms.sh — every platform's specs turn gawk's NLS off.
#
# Incident: sys-apps/gawk's translations are built with `gmsgfmt -c`, which rejects the
# freshly merged tr.po and fails the compile phase. x86 hit it on 2026-12-24 (thick) and got
# package.use/gawk; the Pi cross build (rpi-backend, 2026-12-30) died on the same package
# because only specs-x86 had the file. Every specs-*/portage that has a package.use/ must
# carry it, or one platform's build fails on a package another already fixed.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
P=0; F=0
ok()  { P=$((P+1)); printf '  PASS %s\n' "$1"; }
bad() { F=$((F+1)); printf '  FAIL %s\n' "$1" >&2; }
n=0
for d in "${REPO}"/specs-*/portage; do
    [ -d "${d}/package.use" ] || continue
    n=$((n+1)); name="$(basename "$(dirname "${d}")")"
    if grep -qE '^sys-apps/gawk[[:space:]]+-nls[[:space:]]*$' "${d}/package.use/gawk" 2>/dev/null; then
        ok "${name}: package.use/gawk sets -nls"
    else
        bad "${name}: package.use/gawk missing or does not set sys-apps/gawk -nls"
    fi
done
[ "${n}" -ge 10 ] && ok "checked ${n} platforms" || bad "only ${n} platforms found (want >= 10)"
printf '%s passed, %s failed\n' "${P}" "${F}"
[ "${F}" -eq 0 ]
