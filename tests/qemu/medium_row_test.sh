#!/usr/bin/env bash
# medium_row_test.sh — run-qemu-docker.sh --medium makes ONE Frite live/installer medium
# the only row (those names carry .live/.installer after the build stamp, so
# discover_rows does not list them), refuses anything else, and the entrypoint's
# medium mode is wired (launch-arm.sh --medium, no golden-disk kernel extraction).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN="${HERE}/run-qemu-docker.sh"; ENT="${HERE}/docker-entrypoint.sh"
T="$(mktemp -d "${TMPDIR:-/tmp}/medium-row.XXXXXX")"; trap 'rm -rf "${T}"' EXIT
pass=0; fail=0
ok()  { echo "  PASS $*"; pass=$((pass+1)); }
bad() { echo "  FAIL $*"; fail=$((fail+1)); }

# run-qemu-docker.sh insists on a docker CLI before it lists anything; CI's alpine job has none,
# and --list never runs a container, so a stub that answers "fine" is all it needs.
mkdir -p "${T}/bin"; printf '#!/bin/sh\nexit 0\n' > "${T}/bin/docker"; chmod +x "${T}/bin/docker"
PATH="${T}/bin:${PATH}"

stem="snap-frite-la-frite-arm64-desktop-test-20261222T104724Z"
head -c 4096 /dev/zero > "${T}/${stem}.live.img"
head -c 4096 /dev/zero > "${T}/${stem}.installer.img"
head -c 4096 /dev/zero > "${T}/not-a-medium.img"

out="$(bash "${RUN}" --medium "${T}/${stem}.live.img" --work "${T}/w" --list 2>&1)"
[ "$(grep -c '^1 .*frite .*desktop .*live' <<<"${out}")" = 1 ] && ok "live medium is the single row" || bad "live row: ${out}"
grep -q '1 row(s) runnable' <<<"${out}" && ok "exactly one row" || bad "row count"

out="$(bash "${RUN}" --medium "${T}/${stem}.installer.img" --work "${T}/w" --list 2>&1)"
grep -q 'frite .*desktop .*installer' <<<"${out}" && ok "installer medium listed as env=installer" || bad "installer row: ${out}"

out="$(bash "${RUN}" --medium "${T}/not-a-medium.img" --work "${T}/w" --list 2>&1)"; rc=$?
{ [ "${rc}" -ne 0 ] && grep -q 'live.img or .*installer.img' <<<"${out}"; } && ok "a golden .img is refused" || bad "golden refused: rc=${rc} ${out}"

out="$(bash "${RUN}" --medium "${T}/missing.live.img" --work "${T}/w" --list 2>&1)"; rc=$?
[ "${rc}" -ne 0 ] && ok "a missing file is refused" || bad "missing file accepted"

grep -q 'LAUNCH_DISK=(--medium "${IMG}")' "${ENT}" && ok "entrypoint hands the launcher --medium" || bad "entrypoint --medium wiring"
grep -q 'MEDIUM_MODE' "${ENT}" && grep -q 'K8S_ROLE="none"' "${ENT}" && ok "medium mode skips the golden payload and keeps the display door" || bad "medium mode wiring"

echo "== RESULT: ${pass} passed, ${fail} failed =="
[ "${fail}" -eq 0 ]
