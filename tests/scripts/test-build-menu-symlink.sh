#!/usr/bin/env bash
# test-build-menu-symlink.sh — scripts/build-menu.sh starts through the symlink the
# first-run bootstrap installs (~/.local/bin/hugmesh-build-menu, #653).
#
# Before #653 the script took SCRIPT_DIR from the LINK's own directory, so it sourced
# <bin>/_first-run-lib.sh ("No such file") and refused with "must run inside the
# hugmesh-generator repo". Three shapes, as in test-studio-launch.sh 5a: an absolute
# link, a RELATIVE link, and a link to a link.
#
# NOTHING here builds or installs: the menu runs with NO_TUI=1 and an empty stdin, so it
# renders the main menu and quits without selecting anything. HOME and the first-run
# state are scratch directories, pre-stamped CURRENT so the bootstrap short-circuits.
#
#   bash tests/scripts/test-build-menu-symlink.sh
set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${TEST_DIR}/../.." && pwd)"
MENU="${REPO_DIR}/scripts/build-menu.sh"
BASH_BIN="$(command -v bash)"

SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH}"' EXIT
export HOME="${SCRATCH}/home"
export HUGMESH_STUDIO_STATE_DIR="${SCRATCH}/state"
export HUGMESH_BIN_DIR="${SCRATCH}/state/bin"
mkdir -p "${HOME}" "${HUGMESH_STUDIO_STATE_DIR}"
# shellcheck source=/dev/null
. "${REPO_DIR}/scripts/_first-run-lib.sh"
printf '%s\n' "${FIRST_RUN_LIB_VERSION}" > "${HUGMESH_STUDIO_STATE_DIR}/first-run.stamp"

PASS=0; FAIL=0
_ok()  { PASS=$((PASS+1)); }
_bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1" >&2; }

lnk="${SCRATCH}/links"
# The cwd sits at a DIFFERENT depth from bin/, so a relative target wrongly resolved
# against the cwd instead of the link's own directory lands somewhere else.
mkdir -p "${lnk}/bin" "${lnk}/chain" "${lnk}/cwd/a/b"
ln -s "${MENU}" "${lnk}/bin/hugmesh-build-menu"
( cd "${lnk}/bin" && ln -s "$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "${MENU}" "${lnk}/bin")" hugmesh-build-menu-rel )
ln -s "${lnk}/bin/hugmesh-build-menu" "${lnk}/chain/hugmesh-build-menu"

for via in "${MENU}" "${lnk}/bin/hugmesh-build-menu" "${lnk}/bin/hugmesh-build-menu-rel" "${lnk}/chain/hugmesh-build-menu"; do
    name="${via#"${SCRATCH}"/}"
    [ "${via}" = "${MENU}" ] || { [ -L "${via}" ] && _ok || _bad "${name}: the fixture is not a symlink"; }
    out="$(cd "${lnk}/cwd/a/b" && NO_TUI=1 timeout 60 "${BASH_BIN}" "${via}" </dev/null 2>&1)"; rc=$?
    [ "${rc}" -eq 0 ] && _ok || _bad "${name}: exit ${rc}, want 0: ${out}"
    printf '%s\n' "${out}" | grep -a 'No such file' >/dev/null \
        && _bad "${name}: reports a missing file: ${out}" || _ok
    printf '%s\n' "${out}" | grep -a 'must run inside the hugmesh-generator repo' >/dev/null \
        && _bad "${name}: did not find the repo: ${out}" || _ok
    printf '%s\n' "${out}" | grep -aq '^== Main ==' && _ok || _bad "${name}: main menu not shown: ${out}"
done

# The hop cap: a link CYCLE ends instead of spinning. The OS refuses to start a script
# through a cyclic link, so the resolver is driven directly by sourcing the script (its
# BASH_SOURCE guard keeps the menu from starting).
cyc="${SCRATCH}/cyc"; mkdir -p "${cyc}"
ln -s "${cyc}/b" "${cyc}/a"
ln -s "${cyc}/a" "${cyc}/b"
cyc_out="$(timeout 20 "${BASH_BIN}" -c '. "$1" >/dev/null 2>&1; _build_menu_realpath "$2"' _ "${MENU}" "${cyc}/a" 2>/dev/null)"; cyc_rc=$?
[ "${cyc_rc}" -eq 0 ] && _ok || _bad "link cycle: the resolver should return, got exit ${cyc_rc}"
[ -L "${cyc_out}" ] && _ok || _bad "link cycle: the resolver should end on a link of the cycle, got '${cyc_out}'"

printf 'test-build-menu-symlink: %d passed, %d failed\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ]
