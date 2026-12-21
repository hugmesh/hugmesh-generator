#!/usr/bin/env bash
# test-trust-ca-flag.sh — pins the builders' extra-trust-anchor flag (issue #588):
#
#     --trust-ca FILE        (repeatable) a PEM file of CA certificates to bake
#
# on the two builders that take it (x86 and rpi5 — the Studio emits it for their
# desktop client builds, core/config.py _trust_ca_args). Nothing here greps for a
# function name and calls that a pass: each builder is EXECUTED with --print-plan,
# which runs the real argument loop and the real validation block and stops before
# any build step (no root, no network), and the lib's bake is EXECUTED against a
# sandbox sysroot, whose bundle openssl then verifies a certificate against.
#
# Per builder:
#   A. two valid files are accepted and the plan names them, in order, by their
#      in-image names (PLAN_TRUST_CA=hugmesh-trust-01-<name>.crt,...);
#   B. a plan with no flag has no PLAN_TRUST_CA line (omit-the-default);
#   C. each unusable file is REFUSED with a --trust-ca message and exit 1: missing,
#      a directory, a private key, no certificate block, a cut-short block, not
#      parseable, the same file twice, a missing value, an option as the value;
#   D. --help documents the flag;
#   E. the bake call is in the builder and not commented out.
# Once, against the lib:
#   F. a bake lands each file 0644 under /usr/local/share/ca-certificates with only
#      its certificate blocks, appends them to an existing bundle so openssl verifies
#      against it, creates no bundle where there is none, and does nothing without
#      the flag.
#
# Offline, no root, no docker. Needs openssl (to make the test certificates).
# Exit 0 = all pass, 1 = a check failed.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${REPO}/scripts/_trust-ca-lib.sh"
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }

command -v openssl >/dev/null 2>&1 || { echo "  FAIL openssl is needed to make the test certificates"; exit 1; }

SCR="$(mktemp -d "${TMPDIR:-/tmp}/trust-ca-flag.XXXXXX")" || { echo "  FAIL no scratch dir"; exit 1; }
trap 'rm -rf "${SCR}"' EXIT
WD="${SCR}/work"; CA="${SCR}/ca"
mkdir -p "${SCR}/cwd" "${CA}"

echo "== --trust-ca on the x86 and rpi5 builders (#588) =="

# ── fixtures ──────────────────────────────────────────────────────────────────
mkcert() {  # <cn> <cert-out> <key-out>
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=$1" \
        -keyout "$3" -out "$2" >/dev/null 2>&1
}
mkcert "Trust Test Root" "${CA}/root ca.pem" "${CA}/root.key" || { echo "  FAIL openssl could not make a certificate"; exit 1; }
mkcert "Trust Test Second" "${CA}/second.crt" "${CA}/second.key"
# a leaf signed by the root, for the openssl verify in F
openssl req -newkey rsa:2048 -nodes -subj "/CN=leaf.test" -keyout "${CA}/leaf.key" -out "${CA}/leaf.csr" >/dev/null 2>&1
openssl x509 -req -in "${CA}/leaf.csr" -CA "${CA}/root ca.pem" -CAkey "${CA}/root.key" -CAcreateserial \
    -days 30 -out "${CA}/leaf.crt" >/dev/null 2>&1
# unusable files
{ echo "# a comment that must not travel"; cat "${CA}/root ca.pem"; } > "${CA}/commented.pem"
cat "${CA}/root ca.pem" "${CA}/root.key" > "${CA}/with-key.pem"
echo "not a certificate" > "${CA}/plain.txt"
head -n 5 "${CA}/root ca.pem" > "${CA}/cut.pem"
printf -- '-----BEGIN CERTIFICATE-----\nnot base64 at all\n-----END CERTIFICATE-----\n' > "${CA}/garbage.pem"
mkdir -p "${CA}/adir"

norm() { sed -e 's/\x1b\[[0-9;]*m//g'; }
run() {  # <builder> <args...> -> OUT, RC, ${SCR}/out.txt
    local b="$1"; shift
    OUT="$(cd "${SCR}/cwd" && timeout 120 bash "${b}" -w "${WD}" "$@" 2>&1)"
    RC=$?
    OUT="$(printf '%s\n' "${OUT}" | norm)"
    printf '%s\n' "${OUT}" > "${SCR}/out.txt"
}
role_for() { case "$(basename "$1")" in build-x86-host-stage4.sh) echo "laptop" ;; *) echo "desktop" ;; esac; }

# ── per builder ───────────────────────────────────────────────────────────────
for b in "${REPO}/build-x86-host-stage4.sh" "${REPO}/build-rpi5-stage4.sh"; do
    n="$(basename "${b}" -stage4.sh)"; n="${n#build-}"
    R=(--role "$(role_for "${b}")")

    run "${b}" "${R[@]}" --print-plan
    if [ "${RC}" -ne 0 ]; then
        bad "${n}: the no-flag --print-plan baseline failed (rc=${RC}): $(tail -1 "${SCR}/out.txt")"
        continue
    fi
    # B
    if grep -q '^PLAN_TRUST_CA=' "${SCR}/out.txt"; then
        bad "${n}: a plan built with no --trust-ca carries a PLAN_TRUST_CA line"
    else
        ok "${n}: no flag -> no PLAN_TRUST_CA line"
    fi
    # A
    run "${b}" "${R[@]}" --trust-ca "${CA}/root ca.pem" --trust-ca "${CA}/second.crt" --print-plan
    if [ "${RC}" -eq 0 ] && grep -qx 'PLAN_TRUST_CA=hugmesh-trust-01-root_ca.crt,hugmesh-trust-02-second.crt' "${SCR}/out.txt"; then
        ok "${n}: two files -> PLAN_TRUST_CA names both, in order"
    else
        bad "${n}: valid --trust-ca files not threaded (rc=${RC}): $(grep -m1 'PLAN_TRUST_CA\|ERROR\|Unknown' "${SCR}/out.txt" || tail -1 "${SCR}/out.txt")"
    fi
    # C
    refuse() {  # <label> <expected-fragment> <args...>
        local label="$1" frag="$2"; shift 2
        run "${b}" "${R[@]}" "$@" --print-plan
        if [ "${RC}" -eq 1 ] && grep -q -- "--trust-ca.*${frag}" "${SCR}/out.txt"; then
            ok "${n}: refuses ${label}"
        else
            bad "${n}: did NOT refuse ${label} (rc=${RC}): $(grep -m1 'ERROR\|PLAN_TRUST_CA' "${SCR}/out.txt" || tail -1 "${SCR}/out.txt")"
        fi
    }
    refuse "a missing file"            "file not found"        --trust-ca "${CA}/nope.pem"
    refuse "a directory"               "not a regular file"    --trust-ca "${CA}/adir"
    refuse "a file with a private key" "PRIVATE KEY"           --trust-ca "${CA}/with-key.pem"
    refuse "a file with no certificate" "no -----BEGIN CERTIFICATE"  --trust-ca "${CA}/plain.txt"
    refuse "a cut-short certificate"   "cut short"             --trust-ca "${CA}/cut.pem"
    refuse "a block openssl cannot read" "openssl cannot read" --trust-ca "${CA}/garbage.pem"
    refuse "the same file twice"       "twice"                 --trust-ca "${CA}/second.crt" --trust-ca "${CA}/second.crt"
    refuse "a missing value"           "needs a value"         --trust-ca ""
    refuse "an option as the value"    "needs a value"         --trust-ca --print-plan
    # D
    run "${b}" --help
    if grep -q -- '--trust-ca' "${SCR}/out.txt"; then
        ok "${n}: --help documents --trust-ca"
    else
        bad "${n}: --help does not mention --trust-ca"
    fi
    # E — the bake needs a real sysroot (F executes it); here the call site is read,
    # with comment lines stripped so a commented-out call does not count.
    # (a FILE, never a pipe: `grep -v | grep -q` can die of SIGPIPE under pipefail)
    grep -v '^[[:space:]]*#' "${b}" > "${SCR}/live.txt"
    if grep -qxF 'trust_ca_bake "${SYSROOT}"' "${SCR}/live.txt"; then
        ok "${n}: calls trust_ca_bake \"\${SYSROOT}\""
    else
        bad "${n}: no live trust_ca_bake \"\${SYSROOT}\" call"
    fi
done

# ── F. the bake, executed ─────────────────────────────────────────────────────
echo "== trust_ca_bake against a sandbox sysroot =="
bake_in() {  # <sysroot> <files...> — run the lib in a subshell as a builder would
    local root="$1"; shift
    (
        err()  { echo "ERROR: $1" >&2; }
        info() { echo "$1"; }
        # shellcheck source=scripts/_trust-ca-lib.sh
        source "${LIB}"
        for f in "$@"; do trust_ca_add "${f}"; done
        trust_ca_check
        trust_ca_bake "${root}"
    )
}

ROOT="${SCR}/root"
mkdir -p "${ROOT}/etc/ssl/certs"
printf 'existing bundle content' > "${ROOT}/etc/ssl/certs/ca-certificates.crt"   # no trailing newline
bake_in "${ROOT}" "${CA}/commented.pem" "${CA}/second.crt" > "${SCR}/bake.log" 2>&1
rc=$?
D="${ROOT}/usr/local/share/ca-certificates"
if [ "${rc}" -eq 0 ] && [ -f "${D}/hugmesh-trust-01-commented.crt" ] && [ -f "${D}/hugmesh-trust-02-second.crt" ]; then
    ok "both files land under /usr/local/share/ca-certificates with their in-image names"
else
    bad "the bake did not land both files (rc=${rc}): $(tail -2 "${SCR}/bake.log")"
fi
m="$(stat -c %a "${D}/hugmesh-trust-01-commented.crt" 2>/dev/null)"
[ "${m}" = "644" ] && ok "a baked file is 0644" || bad "a baked file is mode '${m}', not 644"
if grep -q 'comment that must not travel' "${D}/hugmesh-trust-01-commented.crt"; then
    bad "a comment line in the source file travelled into the image"
elif cmp -s "${D}/hugmesh-trust-01-commented.crt" "${CA}/root ca.pem"; then
    ok "only the certificate block is baked (the comment stays on the build host)"
else
    bad "the baked file is not exactly the certificate block of its source"
fi
B="${ROOT}/etc/ssl/certs/ca-certificates.crt"
if [ "$(head -n1 "${B}")" = "existing bundle content" ]; then
    ok "the bundle keeps its old content, and the first new block starts on its own line"
else
    bad "the bundle's old content was changed or the new block was glued to it: $(head -n1 "${B}")"
fi
if openssl verify -CAfile "${B}" "${CA}/leaf.crt" >/dev/null 2>&1; then
    ok "openssl verifies a certificate the baked root signed, against the baked bundle"
else
    bad "openssl does not verify the leaf against the baked bundle"
fi
if [ "$(grep -c '^-----BEGIN CERTIFICATE-----' "${B}")" -eq 2 ]; then
    ok "the bundle gained exactly the two baked certificates"
else
    bad "the bundle has $(grep -c '^-----BEGIN CERTIFICATE-----' "${B}") certificate blocks, not 2"
fi

ROOT2="${SCR}/root2"; mkdir -p "${ROOT2}/etc"
bake_in "${ROOT2}" "${CA}/second.crt" > "${SCR}/bake2.log" 2>&1
if [ -f "${ROOT2}/usr/local/share/ca-certificates/hugmesh-trust-01-second.crt" ] \
   && [ ! -e "${ROOT2}/etc/ssl/certs/ca-certificates.crt" ]; then
    ok "with no bundle in the sysroot the anchor still lands and no bundle is invented"
else
    bad "a sysroot without a bundle was handled wrongly: $(ls -R "${ROOT2}" | head -5)"
fi
grep -q 'not in the sysroot yet' "${SCR}/bake2.log" \
    && ok "the build log says the anchor waits for update-ca-certificates" \
    || bad "the build log is silent about the missing bundle"

ROOT3="${SCR}/root3"; mkdir -p "${ROOT3}/etc/ssl/certs"; : > "${ROOT3}/etc/ssl/certs/ca-certificates.crt"
bake_in "${ROOT3}" > /dev/null 2>&1
if [ ! -e "${ROOT3}/usr/local/share/ca-certificates" ] && [ ! -s "${ROOT3}/etc/ssl/certs/ca-certificates.crt" ]; then
    ok "no --trust-ca -> nothing is created or changed"
else
    bad "a bake with no --trust-ca changed the sysroot"
fi

echo
echo "trust-ca flag: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
