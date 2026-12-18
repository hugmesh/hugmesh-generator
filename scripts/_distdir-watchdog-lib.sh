#!/usr/bin/env bash
# _distdir-watchdog-lib.sh — SOURCED helper: warn when a distfile download that
# the payload merges started in the background has stopped growing.
#
# Issue #322, box 3 ("the DISTDIR-growth watchdog beside _emerge_notice_sink").
#
# WHY. On 2026-09-08 a standalone-thick x86 build sat for more than an hour with
# CPU at 0.5% and an unchanged log byte count: portage was blocked on a
# background fetch of a 1.02 GB GitHub archive that had stopped moving at 10%,
# and nothing in the build said so. Slice 1 (PR #393) put a rate floor under the
# fetcher and slice 2 (PR #407) fetches the whole graph in the foreground before
# the first payload merge, so the measured case is now bounded and reported by
# name. The merges still fetch whatever the pre-fetch did not resolve, though,
# and a portage background fetch prints nothing while it runs. This watchdog is
# the "say something" half: while a merge runs, it looks at the in-progress
# downloads in DISTDIR and prints one WARN line when they have written no bytes
# for a while, so the log and the Studio show a cause instead of a frozen
# package counter.
#
# WHAT IT LOOKS AT. Portage downloads into "<distfile>.__download__" in DISTDIR
# and renames it when the transfer ends. So the watchdog sums the sizes of those
# files once per interval. No such file means no fetch in flight, which resets
# the clock. A file that exists and a total that has not grown for STALL seconds
# is the stall.
#
# WHAT IT NEVER DOES. It removes nothing, kills nothing and fails nothing. A
# wedged fetch is cleared by killing the fetcher, never by deleting its partial:
# portage respawns the fetcher at once, so the file removed is usually the one
# the NEW fetcher just created, and it then writes into an unlinked inode (248 MB
# went nowhere on 2026-09-08). The WARN line says so to the operator.
#
# CONTRACT WITH THE CALLER
#   hugmesh_distdir_watchdog_start   start the background loop (idempotent).
#   hugmesh_distdir_watchdog_stop    stop it and wait for it (idempotent).
# Both always return 0. The loop also ends by itself within one tick (5 s) when
# the shell that started it is gone, so an "exit 1" between start and stop does
# not leave it running.
#
# HOST TRAPS this file is written against (the same ones as the pre-fetch lib):
#   * bash 5.3 localises every name in `local a=$1 b=$a` before assigning, so
#     every `local` here declares ONE name.
#   * the caller may or may not have `set -e`/`set -u`/`pipefail`; nothing here
#     depends on either being set.

# Seconds between two looks at DISTDIR.
HUGMESH_WATCHDOG_INTERVAL="${HUGMESH_WATCHDOG_INTERVAL:-60}"
# Seconds with a download in flight and no growth before the first WARN, and
# between two WARNs about the same stall.
HUGMESH_WATCHDOG_STALL="${HUGMESH_WATCHDOG_STALL:-600}"
# The directory to watch. Empty means "ask portage, else the spec default".
HUGMESH_WATCHDOG_DISTDIR="${HUGMESH_WATCHDOG_DISTDIR:-}"
# Seconds between two checks that the starting shell is still alive. Kept short
# so the loop, which holds the build log's stdout, ends soon after an "exit".
HUGMESH_WATCHDOG_TICK="${HUGMESH_WATCHDOG_TICK:-5}"
# Log-line prefix, matching the builder's own ("build-x86").
HUGMESH_WATCHDOG_TAG="${HUGMESH_WATCHDOG_TAG:-build-x86}"
# PID of the running loop, empty when none.
HUGMESH_WATCHDOG_PID=""

_hugmesh_watchdog_say() {
    echo "[${HUGMESH_WATCHDOG_TAG}] $*"
}

# _hugmesh_watchdog_distdir -> the DISTDIR to watch.
_hugmesh_watchdog_distdir() {
    local d
    d="${HUGMESH_WATCHDOG_DISTDIR}"
    if [ -z "${d}" ] && command -v portageq >/dev/null 2>&1; then
        d="$(portageq envvar DISTDIR 2>/dev/null)" || d=""
    fi
    [ -n "${d}" ] || d="/var/cache/distfiles"
    printf '%s' "${d}"
}

# _hugmesh_watchdog_sample <distdir> -> "<total bytes> <name> <name> ..." of the
# in-progress downloads, or "" when there are none.
_hugmesh_watchdog_sample() {
    local dir
    local total
    local names
    local f
    local sz
    dir="${1:-}"
    total=0
    names=""
    [ -d "${dir}" ] || return 0
    for f in "${dir}"/*.__download__; do
        [ -f "${f}" ] || continue
        sz="$(stat -c %s "${f}" 2>/dev/null)" || sz=0
        case "${sz}" in ''|*[!0-9]*) sz=0 ;; esac
        total=$((total + sz))
        f="${f##*/}"
        names="${names} ${f%.__download__}"
    done
    [ -n "${names}" ] || return 0
    printf '%s%s' "${total}" "${names}"
}

# _hugmesh_watchdog_loop <distdir> <parent pid> — the body of the background job.
_hugmesh_watchdog_loop() {
    local dir
    local parent
    local last
    local still
    local warned
    local sample
    local total
    local names
    local waited
    dir="$1"
    parent="$2"
    last=""
    still=0
    warned=0
    while kill -0 "${parent}" 2>/dev/null; do
        waited=0
        while [ "${waited}" -lt "${HUGMESH_WATCHDOG_INTERVAL}" ]; do
            sleep "${HUGMESH_WATCHDOG_TICK}" </dev/null >/dev/null 2>&1
            waited=$((waited + HUGMESH_WATCHDOG_TICK))
            kill -0 "${parent}" 2>/dev/null || return 0
        done
        sample="$(_hugmesh_watchdog_sample "${dir}")"
        if [ -z "${sample}" ]; then
            if [ "${warned}" -eq 1 ]; then
                _hugmesh_watchdog_say "INFO: the stalled distfile download has ended (no download in progress in ${dir})."
            fi
            last=""
            still=0
            warned=0
            continue
        fi
        total="${sample%% *}"
        names="${sample#* }"
        if [ "${total}" != "${last}" ]; then
            if [ "${warned}" -eq 1 ] && [ -n "${last}" ]; then
                _hugmesh_watchdog_say "INFO: distfile download moving again (${names}: ${total} bytes)."
            fi
            last="${total}"
            still=0
            warned=0
            continue
        fi
        still=$((still + waited))
        if [ "${still}" -ge "${HUGMESH_WATCHDOG_STALL}" ]; then
            _hugmesh_watchdog_say "WARN: distfile download stalled: ${names} has written no bytes for $((still / 60)) min (${total} bytes so far, in ${dir}). The build is waiting on this fetch, not hung. Do NOT delete the .__download__ file: portage respawns the fetcher and the new one writes into a deleted file. To clear it, kill the fetcher (curl or wget), or place a digest-verified copy under the final name."
            still=0
            warned=1
        fi
    done
    return 0
}

hugmesh_distdir_watchdog_start() {
    local dir
    if [ -n "${HUGMESH_WATCHDOG_PID}" ] && kill -0 "${HUGMESH_WATCHDOG_PID}" 2>/dev/null; then
        return 0
    fi
    dir="$(_hugmesh_watchdog_distdir)"
    _hugmesh_watchdog_loop "${dir}" "$$" &
    HUGMESH_WATCHDOG_PID="$!"
    return 0
}

hugmesh_distdir_watchdog_stop() {
    local pid
    pid="${HUGMESH_WATCHDOG_PID}"
    HUGMESH_WATCHDOG_PID=""
    [ -n "${pid}" ] || return 0
    kill "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true
    return 0
}
