#!/usr/bin/env bash
# test-distdir-watchdog.sh — the DISTDIR watchdog (issue #322 box 3), EXECUTED.
#
# scripts/_distdir-watchdog-lib.sh is SOURCED (the real file) and driven against
# a temporary DISTDIR with fake "<distfile>.__download__" files whose sizes the
# legs control: a stalled download, a growing one, a stall that recovers, a
# stall that ends, and an empty directory. Intervals are shrunk to one second so
# the whole suite runs in well under a minute. No portage, no network, no root.
#
# Plus the CALL-SITE pins: the staging cp, the in-chroot source with its no-op
# fallback, the start between _emerge_notice_sink and the world merge, and the
# stop after the image merge.
#
# HOST TRAPS: no `| grep -q` under pipefail (grep reads a FILE and drains to
# /dev/null); `grep -a` everywhere; every dynamic leg runs under `timeout`.
set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${TEST_DIR}/../.." && pwd)"
LIB="${REPO}/scripts/_distdir-watchdog-lib.sh"
BUILDER="${REPO}/build-x86-host-stage4.sh"
WALL="${WALL:-30}"

P=0; F=0
ok()  { P=$((P+1)); echo "  PASS $*"; }
bad() { F=$((F+1)); echo "  FAIL $*"; }

TDIR="$(mktemp -d)"
trap 'rm -rf "${TDIR}"' EXIT

[ -f "${LIB}" ] || { echo "MISSING: ${LIB}"; exit 2; }
[ -f "${BUILDER}" ] || { echo "MISSING: ${BUILDER}"; exit 2; }

echo "== DISTDIR watchdog: the lib, executed =="

# run_leg NAME SCRIPT — runs SCRIPT in a fresh `bash -euo pipefail` (the chroot
# heredoc runs under -eo pipefail) with the lib sourced and a fresh DISTDIR at
# ${D}; output lands in ${TDIR}/NAME.out, the exit status in ${TDIR}/NAME.rc.
run_leg() {
    local name
    local body
    name="$1"
    body="$2"
    mkdir -p "${TDIR}/${name}.d"
    timeout "${WALL}" env D="${TDIR}/${name}.d" LIB="${LIB}" \
        HUGMESH_WATCHDOG_DISTDIR="${TDIR}/${name}.d" \
        HUGMESH_WATCHDOG_INTERVAL=1 HUGMESH_WATCHDOG_TICK=1 HUGMESH_WATCHDOG_STALL=2 \
        bash -euo pipefail -c ". \"\${LIB}\"; ${body}" > "${TDIR}/${name}.out" 2>&1
    echo "$?" > "${TDIR}/${name}.rc"
}
has() { grep -a -- "$2" "${TDIR}/$1.out" >/dev/null 2>&1; }
rc_of() { cat "${TDIR}/$1.rc"; }

# w1: a download that never grows is reported by name, once per stall period,
# and the partial is left exactly where it was.
run_leg w1 'head -c 1000 /dev/zero > "${D}/noto-20260701.tar.gz.__download__"
hugmesh_distdir_watchdog_start; sleep 5; hugmesh_distdir_watchdog_stop'
if [ "$(rc_of w1)" = 0 ] && has w1 'WARN: distfile download stalled: noto-20260701.tar.gz has written no bytes' \
   && has w1 '1000 bytes so far'; then
    ok "w1: a stalled download is reported with its distfile name and byte count"
else
    bad "w1: rc=$(rc_of w1), output:"; sed 's/^/        /' "${TDIR}/w1.out"
fi
if [ -f "${TDIR}/w1.d/noto-20260701.tar.gz.__download__" ] \
   && [ "$(stat -c %s "${TDIR}/w1.d/noto-20260701.tar.gz.__download__")" = 1000 ]; then
    ok "w1: the partial download is not removed or touched"
else
    bad "w1: the watchdog removed or changed the partial download"
fi
if has w1 'Do NOT delete the .__download__ file'; then
    ok "w1: the WARN tells the operator not to delete the partial"
else
    bad "w1: the WARN does not carry the never-delete warning"
fi

# w2: a download that keeps growing is never reported.
run_leg w2 'f="${D}/big.tar.gz.__download__"; : > "${f}"
hugmesh_distdir_watchdog_start
for i in 1 2 3 4 5 6 7 8 9 10; do head -c 100 /dev/zero >> "${f}"; sleep 0.5; done
hugmesh_distdir_watchdog_stop'
if [ "$(rc_of w2)" = 0 ] && ! has w2 'WARN'; then
    ok "w2: a growing download raises no WARN"
else
    bad "w2: rc=$(rc_of w2), output:"; sed 's/^/        /' "${TDIR}/w2.out"
fi

# w3: a stall that starts moving again says so.
run_leg w3 'f="${D}/slow.tar.gz.__download__"; head -c 10 /dev/zero > "${f}"
hugmesh_distdir_watchdog_start; sleep 4
head -c 10 /dev/zero >> "${f}"; sleep 2
hugmesh_distdir_watchdog_stop'
if has w3 'WARN: distfile download stalled: slow.tar.gz' && has w3 'INFO: distfile download moving again (slow.tar.gz: 20 bytes)'; then
    ok "w3: a stall that recovers is reported, then reported as moving again"
else
    bad "w3: output:"; sed 's/^/        /' "${TDIR}/w3.out"
fi

# w4: a stall whose download ends (portage renames the partial) says so.
run_leg w4 'f="${D}/gone.tar.gz.__download__"; head -c 10 /dev/zero > "${f}"
hugmesh_distdir_watchdog_start; sleep 4
mv "${f}" "${D}/gone.tar.gz"; sleep 2
hugmesh_distdir_watchdog_stop'
if has w4 'WARN: distfile download stalled: gone.tar.gz' && has w4 'INFO: the stalled distfile download has ended'; then
    ok "w4: a stall whose download ends is reported as ended"
else
    bad "w4: output:"; sed 's/^/        /' "${TDIR}/w4.out"
fi

# w5: no download in flight is silence, however long it lasts.
run_leg w5 'head -c 10 /dev/zero > "${D}/done.tar.gz"
hugmesh_distdir_watchdog_start; sleep 4; hugmesh_distdir_watchdog_stop'
if [ "$(rc_of w5)" = 0 ] && [ ! -s "${TDIR}/w5.out" ]; then
    ok "w5: finished distfiles alone raise nothing"
else
    bad "w5: rc=$(rc_of w5), output:"; sed 's/^/        /' "${TDIR}/w5.out"
fi

# w6: start is idempotent, stop ends the loop and is idempotent, a stop with no
# start is harmless — all under -euo pipefail.
run_leg w6 'hugmesh_distdir_watchdog_stop
hugmesh_distdir_watchdog_start; a="${HUGMESH_WATCHDOG_PID}"
hugmesh_distdir_watchdog_start; b="${HUGMESH_WATCHDOG_PID}"
[ "${a}" = "${b}" ] || { echo "SECOND-START a=${a} b=${b}"; exit 3; }
hugmesh_distdir_watchdog_stop; hugmesh_distdir_watchdog_stop
if kill -0 "${a}" 2>/dev/null; then echo "STILL-RUNNING"; exit 4; fi
echo DONE'
if [ "$(rc_of w6)" = 0 ] && has w6 '^DONE$'; then
    ok "w6: start and stop are idempotent and stop ends the loop"
else
    bad "w6: rc=$(rc_of w6), output:"; sed 's/^/        /' "${TDIR}/w6.out"
fi

# w7: a shell that exits between start and stop (the builder's "exit 1" paths)
# does not leave the loop running: it ends within a couple of ticks.
run_leg w7 'bash -c ". \"\${LIB}\"; hugmesh_distdir_watchdog_start; echo \"\${HUGMESH_WATCHDOG_PID}\" > \"\${D}/pid\"; exit 1" || true
p="$(cat "${D}/pid")"
# An orphan is reparented to PID 1; in a container whose PID 1 does not reap (the alpine CI
# job), a loop that HAS ended stays a zombie and still answers kill -0. A zombie is ended.
alive() { [ "$(awk "{print \$3}" "/proc/${1}/stat" 2>/dev/null)" ] && [ "$(awk "{print \$3}" "/proc/${1}/stat" 2>/dev/null)" != Z ]; }
n=0
while [ "${n}" -lt 8 ]; do alive "${p}" || break; sleep 1; n=$((n+1)); done
if alive "${p}"; then echo "ORPHAN ${p}"; kill "${p}"; exit 5; fi
echo DONE'
if [ "$(rc_of w7)" = 0 ] && has w7 '^DONE$'; then
    ok "w7: the loop ends by itself when the shell that started it exits"
else
    bad "w7: rc=$(rc_of w7), output:"; sed 's/^/        /' "${TDIR}/w7.out"
fi

echo "== DISTDIR watchdog: the builder's call sites =="

# c1: the lib is staged into the sysroot, next to the pre-fetch lib.
if grep -aF 'cp "${SCRIPT_DIR}/scripts/_distdir-watchdog-lib.sh" "${SYSROOT}/tmp/hugmesh-distdir-watchdog-lib.sh"' "${BUILDER}" >/dev/null; then
    ok "c1: the lib is staged into the payload sysroot"
else
    bad "c1: no staging cp for scripts/_distdir-watchdog-lib.sh"
fi

# c2: sourced in-chroot, with a no-op fallback for both functions.
if grep -a '^    \. /tmp/hugmesh-distdir-watchdog-lib\.sh$' "${BUILDER}" >/dev/null \
   && grep -a '^    hugmesh_distdir_watchdog_start() { return 0; }$' "${BUILDER}" >/dev/null \
   && grep -a '^    hugmesh_distdir_watchdog_stop() { return 0; }$' "${BUILDER}" >/dev/null; then
    ok "c2: the lib is sourced in the chroot, with no-op fallbacks"
else
    bad "c2: the in-chroot source or its no-op fallback is missing"
fi

# c3/c4: start sits after the sink and before the world merge; stop sits after
# the image merge and before the ldconfig refresh that follows it.
ln_of() { grep -an -- "$1" "${BUILDER}" | head -1 | cut -d: -f1; }
sink_ln="$(ln_of '^_emerge_notice_sink() {')"
start_ln="$(ln_of '^hugmesh_distdir_watchdog_start$')"
world_ln="$(ln_of '^echo "==> Emerge group: world"')"
image_ln="$(ln_of '^echo "==> Emerge group: image"')"
stop_ln="$(ln_of '^hugmesh_distdir_watchdog_stop$')"
ldc_ln="$(grep -an '^ldconfig 2>/dev/null || true$' "${BUILDER}" | awk -F: -v i="${image_ln:-0}" '$1>i{print $1; exit}')"
n_start="$(grep -ac '^hugmesh_distdir_watchdog_start$' "${BUILDER}" || true)"
n_stop="$(grep -ac '^hugmesh_distdir_watchdog_stop$' "${BUILDER}" || true)"
if [ -n "${sink_ln}" ] && [ -n "${start_ln}" ] && [ -n "${world_ln}" ] \
   && [ "${sink_ln}" -lt "${start_ln}" ] && [ "${start_ln}" -lt "${world_ln}" ] && [ "${n_start}" = 1 ]; then
    ok "c3: the watchdog starts once, after the sink (line ${sink_ln}) and before the world merge (line ${world_ln})"
else
    bad "c3: sink=${sink_ln:-<none>} start=${start_ln:-<none>} (x${n_start}) world=${world_ln:-<none>}"
fi
if [ -n "${stop_ln}" ] && [ -n "${image_ln}" ] && [ -n "${ldc_ln}" ] \
   && [ "${image_ln}" -lt "${stop_ln}" ] && [ "${stop_ln}" -lt "${ldc_ln}" ] && [ "${n_stop}" = 1 ]; then
    ok "c4: the watchdog stops once, after the image merge (line ${image_ln}) and before ldconfig (line ${ldc_ln})"
else
    bad "c4: image=${image_ln:-<none>} stop=${stop_ln:-<none>} (x${n_stop}) ldconfig=${ldc_ln:-<none>}"
fi

# c5: the lib never removes anything (the 2026-09-08 lesson).
if grep -aE '(^|[^a-z_])(rm|unlink|truncate)[[:space:]]' "${LIB}" | grep -av '^[[:space:]]*#' >/dev/null 2>&1; then
    bad "c5: the watchdog lib contains a removal command"
else
    ok "c5: the watchdog lib contains no rm, unlink or truncate"
fi

echo
if [ "${F}" -eq 0 ]; then
    echo "distdir-watchdog: ${P} passed, 0 failed"
else
    echo "distdir-watchdog: ${P} passed, ${F} FAILED"
fi
[ "${F}" -eq 0 ]
