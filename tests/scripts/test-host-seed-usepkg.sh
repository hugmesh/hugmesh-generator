#!/usr/bin/env bash
# test-host-seed-usepkg.sh — the ARM builders' host seeds REUSE the shared host binpkg pool.
#
# Incident (2026-12-30): jetson spent ~3 h and orangepi5 started another ~3 h compiling
# llvm + clang from source for the dev-util/mesa_clc host seed, although the shared
# host-amd64-bdep pool already held both binpkgs. The builders wire that pool (host PKGDIR +
# FEATURES=buildpkg) before the seeds run, but buildpkg only WRITES packages: the seed emerges
# also need --usepkg=y --binpkg-respect-use=y to READ them. With the pool unwired the host
# PKGDIR is empty, so the flags are a no-op.
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
LIB="${REPO}/scripts/_portage-config-lib.sh"
P=0; F=0
ok()  { P=$((P+1)); printf '  PASS %s\n' "$1"; }
bad() { F=$((F+1)); printf '  FAIL %s\n' "$1" >&2; }

# 1. Every one-shot emerge in the lib carries both flags.
n=0
while IFS= read -r line; do
    n=$((n+1))
    pkg="$(printf '%s' "${line}" | grep -oE '(sec-policy|dev-perl|dev-util)/[A-Za-z_-]+' | head -1)"
    if printf '%s' "${line}" | grep -q -- '--usepkg=y' && printf '%s' "${line}" | grep -q -- '--binpkg-respect-use=y'; then
        ok "seed emerge for ${pkg} reuses the pool (--usepkg=y --binpkg-respect-use=y)"
    else
        bad "seed emerge for ${pkg} does not reuse the pool: ${line}"
    fi
done < <(grep -E 'emerge --noreplace --quiet --oneshot' "${LIB}")
[ "${n}" -ge 4 ] && ok "checked ${n} host seed emerges (>= 4)" || bad "only ${n} host seed emerges found (want >= 4)"

# 2. The mesa_clc seed in particular (the 3-hour one) is among them.
grep -E 'emerge .*--usepkg=y.*dev-util/mesa_clc' "${LIB}" >/dev/null \
    && ok "dev-util/mesa_clc seed uses the pool" || bad "dev-util/mesa_clc seed does not use the pool"

# 3. The builders wire the pool BEFORE they call the seeds (else usepkg has nothing to read).
for f in "${REPO}"/build-*-stage4.sh; do
    case "${f}" in *x86*) continue;; esac
    b="$(basename "${f}")"
    w="$(grep -n 'sa_host_bdep_pool_wire' "${f}" | head -1 | cut -d: -f1)"
    s="$(grep -n '^    pcs_seed_host_mesa_clc$' "${f}" | head -1 | cut -d: -f1)"
    if [ -n "${w}" ] && [ -n "${s}" ] && [ "${w}" -lt "${s}" ]; then
        ok "${b}: pool wired (line ${w}) before the seeds (line ${s})"
    else
        bad "${b}: pool wiring (${w:-none}) is not before the mesa_clc seed (${s:-none})"
    fi
done
printf '%s passed, %s failed\n' "${P}" "${F}"
[ "${F}" -eq 0 ]
