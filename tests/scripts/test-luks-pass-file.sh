#!/usr/bin/env bash
# test-luks-pass-file.sh — every builder takes the root-disk passphrase from a
# file, so the Studio and the TUI never put it on the command line (#899).
#
# --luks-pass PASS puts the passphrase on argv, where any local user can read it
# from the process list (and docker inspect shows it for a container build).
# --luks-pass-file FILE is the same passphrase read from a 0600 file, the channel
# --local-pass-file already uses for the login password. This runs each builder's
# own --print-plan dry run (no root, no writes) and checks:
#   1. with no passphrase flag the plan reports LUKS_PASS=none;
#   2. --luks-pass-file FILE (absolute and relative) reports LUKS_PASS=REDACTED,
#      and the passphrase itself is printed nowhere;
#   3. a missing file, or one over the 4096-byte limit, stops the build.
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
P=0
F=0
ok() { P=$((P + 1)); echo "  PASS $*"; }
bad() { F=$((F + 1)); echo "  FAIL $*"; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT
SECRET="luks-test-$$-passphrase"
printf '%s' "${SECRET}" >"${TMP}/luks-pass"
chmod 600 "${TMP}/luks-pass"
head -c 5000 /dev/zero | tr '\0' 'a' >"${TMP}/too-big"

plan() { # <builder> <args...> : the PLAN_LUKS_PASS value, or "rc=N" if it exited non-zero
    local b="$1" out rc
    shift
    out="$(cd "${TMP}" && timeout 120 bash "${REPO}/${b}" --print-plan "$@" 2>&1)"
    rc=$?
    case "${out}" in *"${SECRET}"*) echo "LEAKED"; return ;; esac
    [ "${rc}" -eq 0 ] || { echo "rc=${rc}"; return; }
    printf '%s\n' "${out}" | sed -n 's/^PLAN_LUKS_PASS=//p' | head -1
}

echo "== every builder reads --luks-pass-file =="
n=0
for b in "${REPO}"/build-*-stage4.sh; do
    b="$(basename "${b}")"
    n=$((n + 1))
    [ "$(plan "${b}")" = none ] && ok "${b}: no passphrase -> none" || bad "${b}: no passphrase does not plan none"
    r="$(plan "${b}" --luks-pass-file "${TMP}/luks-pass")"
    [ "${r}" = REDACTED ] && ok "${b}: absolute file -> REDACTED" || bad "${b}: absolute --luks-pass-file planned '${r}'"
    r="$(plan "${b}" --luks-pass-file luks-pass)"
    [ "${r}" = REDACTED ] && ok "${b}: relative file -> REDACTED" || bad "${b}: relative --luks-pass-file planned '${r}'"
    r="$(plan "${b}" --root-unlock-pass-file "${TMP}/luks-pass")"
    [ "${r}" = REDACTED ] && ok "${b}: --root-unlock-pass-file alias" || bad "${b}: --root-unlock-pass-file planned '${r}'"
    case "$(plan "${b}" --luks-pass-file "${TMP}/missing")" in
        rc=*) ok "${b}: a missing file stops the build" ;;
        *) bad "${b}: a missing --luks-pass-file did not stop the build" ;;
    esac
    case "$(plan "${b}" --luks-pass-file "${TMP}/too-big")" in
        rc=*) ok "${b}: a file over 4096 bytes stops the build" ;;
        *) bad "${b}: an oversized --luks-pass-file did not stop the build" ;;
    esac
done
[ "${n}" -ge 10 ] && ok "${n} builders checked" || bad "only ${n} builders found"

echo
echo "${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
