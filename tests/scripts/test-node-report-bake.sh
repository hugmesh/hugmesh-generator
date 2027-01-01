#!/usr/bin/env bash
# test-node-report-bake.sh — the two node REPORT helpers must actually be BAKED into every
# mesh image, and a first boot must actually USE them (hugmesh-generator#748, #1575).
# Unprivileged, no builds, no root, no docker: bash + jq + python3 + coreutils.
#
# THE DEFECT. specs/usr/sbin/hugmesh-device-enrollment-report and
# specs/usr/sbin/hugmesh-node-report-token were baked into no image. provision.sh warned
# "hugmesh-device-enrollment-report missing from image" on every enrolled node, and every
# reporter (the self-report, hugmesh-tor-export-sync, the network link report) fell back to
# the legacy credential without a word, so the per-device ROLE_NODE_REPORT client that
# provision_node_report_credential() installs was never used on a real node.
#
# Checks (the same method as tests/node-storage/test-bake-coverage.sh):
#   [bake-effect]    source scripts/_node-report-bake-lib.sh and RUN bake_node_report
#                    against a sandbox sysroot: both helpers at /usr/sbin, mode 755,
#                    byte-identical to specs; the marker dir exists.
#   [cron-path]      on a split-usr sysroot the token helper is ALSO reachable as
#                    /usr/bin/hugmesh-node-report-token (cronie's PATH is /usr/bin:/bin and
#                    every caller runs it by its bare name); on a merged-usr sysroot (sbin
#                    -> bin) no link is made, and the real file survives the bake.
#   [bake-reachable] every build-*-stage4.sh sources the lib and calls it on a path a mesh
#                    node takes (bash's own parser via tests/lib/bake-reach-lib.sh;
#                    fail-closed on an unknown gate).
#   [enable-effect]  the REAL provision.sh first boot against the baked sysroot: on an
#                    ADMIN (registry-enrolled) node the self-report RUNS (its own log line
#                    appears, the "missing from image" warning does not); with a
#                    KEYS/node-report/ credential on the stick, the baked token helper,
#                    found by bare name on the cron PATH, reads what provision installed
#                    and asks the token URL for a client-credentials token.
#   [degrade]        the same first boot against an UNBAKED sysroot warns and completes.
#
# Every check carries negative controls: the checker is re-run against staged copies with
# one injected defect each, and each must go red.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=tests/node-storage/provision-sandbox.sh
source "${REPO}/tests/node-storage/provision-sandbox.sh"

for t in bash jq python3; do
    command -v "${t}" >/dev/null 2>&1 || {
        echo "FATAL: ${t} required (refusing to skip — a skipping gate never guards)" >&2; exit 2; }
done

WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}" 2>/dev/null' EXIT
# The role toggles a builder may gate this bake on, with their value on a mesh image.
declare -A MESH_PROFILE=( [UNAFFILIATED]=false [STANDALONE_IMG]=false )
# shellcheck source=tests/lib/bake-reach-lib.sh
source "${REPO}/tests/lib/bake-reach-lib.sh"

# The bake contract: (spec source | sysroot destination | mode). Asserted by running the
# lib, never by reading it.
SPEC_SRC=(
    "usr/sbin/hugmesh-device-enrollment-report|usr/sbin/hugmesh-device-enrollment-report|755"
    "usr/sbin/hugmesh-node-report-token|usr/sbin/hugmesh-node-report-token|755"
)

# A curl stand-in for the token helper's call: records argv and the -K config, answers a
# token. jq is the real one (the helper parses the answer with it).
mk_token_stubs() {  # <dir>
    local d="$1"
    mkdir -p "${d}"
    cat > "${d}/curl" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "${NRT_STATE}/curl.argv"
prev=""
for a in "$@"; do [ "${prev}" = "-K" ] && cp "${a}" "${NRT_STATE}/curl.cfg"; prev="${a}"; done
printf '{"access_token":"tok-from-stub","token_type":"Bearer"}'
EOF
    chmod +x "${d}/curl"
    ln -sf "$(type -P jq)" "${d}/jq"
}

check_tree() {  # <tree root>
    local T="$1" fails=0
    ok()  { echo "  PASS $*"; }
    bad() { echo "  FAIL $*"; fails=$((fails+1)); }
    local LIB="${T}/scripts/_node-report-bake-lib.sh"
    local PROV="${T}/specs/etc/keys-provision/provision.sh"

    # ── [bake-effect] ─────────────────────────────────────────────────────────
    local SR="${WORK}/sysroot"; rm -rf "${SR}"; mkdir -p "${SR}/usr/sbin" "${SR}/usr/bin"
    if [ ! -r "${LIB}" ]; then
        bad "[bake-effect] no bake helper at scripts/_node-report-bake-lib.sh"
    elif ! ( set -uo pipefail; source "${LIB}"; bake_node_report "${SR}" "${T}/specs" ) \
              > "${WORK}/bake.out" 2>&1; then
        bad "[bake-effect] bake_node_report returned non-zero: $(tail -3 "${WORK}/bake.out" | tr '\n' ' ')"
    else
        ok "[bake-effect] bake_node_report ran clean against a sandbox sysroot"
    fi
    local e src dst mode got
    for e in "${SPEC_SRC[@]}"; do
        src="${T}/specs/${e%%|*}"; dst="${e#*|}"; mode="${dst#*|}"; dst="${dst%%|*}"
        if [ ! -f "${SR}/${dst}" ] || [ -L "${SR}/${dst}" ]; then
            bad "[bake-effect] NOT baked: ${dst}"; continue
        fi
        if ! cmp -s "${src}" "${SR}/${dst}"; then
            bad "[bake-effect] baked ${dst} differs from its spec source ${e%%|*}"; continue
        fi
        got="$(stat -c '%a' "${SR}/${dst}" 2>/dev/null)"
        [ "${got}" = "${mode}" ] && ok "[bake-effect] ${dst} baked, identical, mode ${mode}" \
            || bad "[bake-effect] ${dst} mode ${got}, expected ${mode} (both helpers are EXECUTED)"
    done
    [ -d "${SR}/var/lib/hugmesh/device-registry" ] \
        && ok "[bake-effect] self-report marker dir /var/lib/hugmesh/device-registry created" \
        || bad "[bake-effect] marker dir /var/lib/hugmesh/device-registry NOT created"

    # ── [cron-path] ───────────────────────────────────────────────────────────
    local L="${SR}/usr/bin/hugmesh-node-report-token" CS="${WORK}/cron-state"
    if [ -L "${L}" ] && [ "$(readlink -f "${L}")" = "$(readlink -f "${SR}/usr/sbin/hugmesh-node-report-token")" ]; then
        ok "[cron-path] split usr: /usr/bin/hugmesh-node-report-token links to the /usr/sbin file"
    else
        bad "[cron-path] split usr: no /usr/bin/hugmesh-node-report-token link to /usr/sbin — cron's PATH (/usr/bin:/bin) never finds the helper"
    fi
    # Resolve the bare name the way a cron-run caller does: the sysroot's /usr/bin and a
    # stub dir on PATH, /usr/sbin NOT on it.
    rm -rf "${CS}"; mkdir -p "${CS}"
    local r; r="$(PATH="${SR}/usr/bin:${WORK}/stub-none" command -v hugmesh-node-report-token 2>/dev/null)" || r=""
    [ -n "${r}" ] && [ -x "${r}" ] && ok "[cron-path] the bare name resolves on a PATH without /usr/sbin (${r#"${SR}"})" \
        || bad "[cron-path] the bare name does not resolve on a PATH without /usr/sbin"
    # merged usr: /usr/sbin is a symlink to bin. The bake must leave the real file in place.
    local MR="${WORK}/sysroot-merged"; rm -rf "${MR}"; mkdir -p "${MR}/usr/bin"; ln -s bin "${MR}/usr/sbin"
    if ( set -uo pipefail; source "${LIB}"; bake_node_report "${MR}" "${T}/specs" ) >/dev/null 2>&1 \
       && [ -f "${MR}/usr/bin/hugmesh-node-report-token" ] && [ ! -L "${MR}/usr/bin/hugmesh-node-report-token" ] \
       && cmp -s "${T}/specs/usr/sbin/hugmesh-node-report-token" "${MR}/usr/bin/hugmesh-node-report-token"; then
        ok "[cron-path] merged usr (sbin -> bin): the real helper stays, no self-link"
    else
        bad "[cron-path] merged usr: the bake broke the helper (a link onto itself, or a failed bake)"
    fi

    # ── [bake-reachable] ──────────────────────────────────────────────────────
    local -a BUILDERS
    mapfile -t BUILDERS < <(ls "${T}"/build-*-stage4.sh 2>/dev/null)
    [ "${#BUILDERS[@]}" -ge 10 ] && ok "[bake-reachable] ${#BUILDERS[@]} device builders under test" \
        || bad "[bake-reachable] expected >= 10 build-*-stage4.sh, found ${#BUILDERS[@]}"
    local b name pp ln h rc bad_chain
    for b in "${BUILDERS[@]}"; do
        name="$(basename "${b}")"; pp="${WORK}/pp.${name}.txt"
        if ! pp_dump "${b}" "${pp}"; then
            bad "[bake-reachable] ${name}: bash could not parse it"; continue
        fi
        if ! grep -q '_node-report-bake-lib.sh' "${pp}"; then
            bad "[bake-reachable] ${name} never SOURCES scripts/_node-report-bake-lib.sh"; continue
        fi
        if ! ln="$(pp_lineno "${pp}" 'bake_node_report ')"; then
            bad "[bake-reachable] ${name}: expected exactly one LIVE bake_node_report call"; continue
        fi
        bad_chain=""
        while IFS= read -r h; do
            case "${h}" in
                FUNCTION:__pp_subject) : ;;
                FUNCTION:*) bad_chain="the bake sits inside function ${h#FUNCTION:}() — nothing proves it runs" ;;
                *)
                    gate_reached "${h}"; rc=$?
                    [ "${rc}" -eq 0 ] && continue
                    if [ "${rc}" -eq 2 ]; then bad_chain="unrecognised gate: '${h}'"
                    else bad_chain="gate '${h}' is FALSE on a mesh node — the bake never runs there"; fi ;;
            esac
            [ -n "${bad_chain}" ] && break
        done < <(pp_gate_chain "${pp}" "${ln}")
        [ -n "${bad_chain}" ] && bad "[bake-reachable] ${name}: ${bad_chain}" \
            || ok "[bake-reachable] ${name} calls bake_node_report on a path a mesh node takes"
    done

    # ── [enable-effect] the REAL first boot on an ADMIN node, against the baked sysroot ─
    local SB="${WORK}/sb-enable" SB2="${WORK}/sb-stale"
    if [ ! -r "${PROV}" ]; then
        bad "[enable-effect] cannot read ${PROV}"
    elif ! ps_stage "${SB}" "${PROV}" 2>"${WORK}/stage.err"; then
        bad "[enable-effect] sandbox staging failed: $(tail -2 "${WORK}/stage.err" | tr '\n' ' ')"
    else
        ( set -uo pipefail; source "${LIB}"; bake_node_report "${SB}" "${T}/specs" ) >/dev/null 2>&1
        printf '{"hostname":"sandbox-node","device_registry":{"owner_type":"ADMIN"}}\n' > "${SB}/run/keys/provision.json"
        mkdir -p "${SB}/run/keys/node-report"
        printf 'node-report-sandbox-01\n' > "${SB}/run/keys/node-report/client_id"
        printf 'https://id.mesh.example/api/login/oauth/access_token\n' > "${SB}/run/keys/node-report/token_url"
        ( umask 077; printf 'not-a-real-secret-0123\n' > "${SB}/run/keys/node-report/client_secret" )
        KEYS_PREMOUNTED=1 ps_run "${SB}"
        if grep -q '\[hugmesh-device-enrollment-report ' "${SB}/log/run.out" \
           && ! grep -q 'hugmesh-device-enrollment-report missing from image' "${SB}/log/run.out"; then
            ok "[enable-effect] an ADMIN first boot RAN the baked self-report (its own log line; no 'missing from image')"
        else
            bad "[enable-effect] the self-report did not run on an ADMIN first boot: $(grep -i 'enrollment-report' "${SB}/log/run.out" | head -2 | tr '\n' ' ')"
        fi
        grep -q '=== keys-provision complete ===' "${SB}/log/run.out" \
            && ok "[enable-effect] the first-boot flow ran to completion" \
            || bad "[enable-effect] first-boot flow did not complete: $(tail -3 "${SB}/log/run.out" | tr '\n' ' ')"
        # The token helper, found by bare name on a cron PATH (stubs, the sysroot's
        # /usr/bin, then the host's /usr/bin:/bin for the tools it runs; NO /usr/sbin),
        # reads the node.env and secret provision just wrote. The host's /usr/bin:/bin
        # both stay: alpine keeps bash in /bin but head and tr in /usr/bin.
        local ST="${WORK}/nrt-stub" tok
        mkdir -p "${CS}"; mk_token_stubs "${ST}"
        tok="$(NRT_STATE="${CS}" NODE_ENV="${SB}/etc/hugmesh/registry/node.env" \
               PATH="${ST}:${SB}/usr/bin:/usr/bin:/bin" \
               hugmesh-node-report-token 2>/dev/null)" || tok=""
        if [ "${tok}" = "tok-from-stub" ] \
           && grep -qx 'https://id.mesh.example/api/login/oauth/access_token' "${CS}/curl.argv" 2>/dev/null \
           && grep -q 'client_id=node-report-sandbox-01' "${CS}/curl.cfg" 2>/dev/null \
           && grep -q 'client_secret=not-a-real-secret-0123' "${CS}/curl.cfg" 2>/dev/null \
           && ! grep -q 'not-a-real-secret' "${CS}/curl.argv"; then
            ok "[enable-effect] the baked token helper, by bare name on the cron PATH, used the credential provision installed (secret in the -K file, never on argv)"
        else
            bad "[enable-effect] the baked token helper did not produce a token from the provisioned credential (got '${tok}')"
        fi

        # ── [degrade] an UNBAKED image warns and still completes ───────────────
        if ps_stage "${SB2}" "${PROV}" 2>/dev/null; then
            printf '{"hostname":"stale-node","device_registry":{"owner_type":"ADMIN"}}\n' > "${SB2}/run/keys/provision.json"
            KEYS_PREMOUNTED=1 ps_run "${SB2}"
            if grep -q 'hugmesh-device-enrollment-report missing from image' "${SB2}/log/run.out" \
               && grep -q '=== keys-provision complete ===' "${SB2}/log/run.out"; then
                ok "[degrade] an unbaked image WARNS about the missing self-report and still completes"
            else
                bad "[degrade] an unbaked image must warn AND complete: $(tail -3 "${SB2}/log/run.out" | tr '\n' ' ')"
            fi
        fi
    fi
    return $(( fails > 0 ))
}

stage_tree() {  # <dst> — a writable copy of everything check_tree reads
    local d="$1" e
    rm -rf "${d}"
    mkdir -p "${d}/scripts" "${d}/specs/etc/keys-provision" "${d}/specs/usr/sbin" || return 1
    cp "${REPO}"/build-*-stage4.sh "${d}/" || return 1
    cp "${REPO}/scripts/_node-report-bake-lib.sh" "${d}/scripts/" || return 1
    cp "${REPO}/specs/etc/keys-provision/provision.sh" "${d}/specs/etc/keys-provision/" || return 1
    for e in "${SPEC_SRC[@]}"; do cp "${REPO}/specs/${e%%|*}" "${d}/specs/${e%%|*}" || return 1; done
}

echo "== node report helpers: bake, cron PATH, reachability, first-boot effect =="
echo "-- positive: the repo's own tree must pass every check --"
if ! check_tree "${REPO}"; then
    echo; echo "== node-report bake: FAIL (see above) =="; exit 1
fi

echo
echo "-- negative controls: one injected defect each, each must be caught --"
NEG_P=0; NEG_F=0
expect_catch() {  # <label> <expected [tag]> <injection, run with $T = the staged tree>
    local label="$1" want="$2" inject="$3" T="${WORK}/tree" out rc
    stage_tree "${T}" || { echo "  FAIL negative control: ${label} (staging failed)"; NEG_F=$((NEG_F+1)); return; }
    ( T="${T}"; eval "${inject}" ) || { echo "  FAIL negative control: ${label} (injection failed)"; NEG_F=$((NEG_F+1)); return; }
    out="$(check_tree "${T}" 2>&1)"; rc=$?
    if [ "${rc}" -ne 0 ] && grep -qF "  FAIL ${want}" <<<"${out}"; then
        echo "  PASS negative control: ${label} -> caught by ${want}"; NEG_P=$((NEG_P+1))
    else
        echo "  FAIL negative control: ${label} NOT caught (rc=${rc}); wanted ${want}"; NEG_F=$((NEG_F+1))
        grep -F '  FAIL ' <<<"${out}" | sed 's/^/        /' | head -6
    fi
}

expect_catch "bake disabled (install line commented out)" "[bake-effect]" '
  python3 - "$T/scripts/_node-report-bake-lib.sh" <<"PY"
import sys
p = sys.argv[1]; t = open(p, encoding="utf-8").read()
old = "        install -m \"${mode}\" \"${src}\" \"${dst}\" || { rc=1; continue; }"
assert old in t, "install line not found"
open(p, "w", encoding="utf-8").write(t.replace(old, "        : # " + old.strip(), 1))
PY
'
expect_catch "token helper mis-targeted (copied to /usr/lib)" "[bake-effect]" '
  sed -i "s#|usr/sbin/hugmesh-node-report-token|0755#|usr/lib/hugmesh-node-report-token|0755#" "$T/scripts/_node-report-bake-lib.sh"
'
expect_catch "self-report baked non-executable (0644)" "[bake-effect]" '
  sed -i "s#|usr/sbin/hugmesh-device-enrollment-report|0755#|usr/sbin/hugmesh-device-enrollment-report|0644#" "$T/scripts/_node-report-bake-lib.sh"
'
expect_catch "cron-PATH link dropped" "[cron-path]" '
  sed -i "s#^            ln -sfn ../sbin/hugmesh-node-report-token#            : ln -sfn ../sbin/hugmesh-node-report-token#" "$T/scripts/_node-report-bake-lib.sh"
'
expect_catch "merged-usr guard dropped (link replaces the real file)" "[cron-path]" '
  sed -i "s#&& \[ \"\${sb}\" != \"\${bn}\" \]##" "$T/scripts/_node-report-bake-lib.sh"
  ! grep -q "sb}\" != \"\${bn}" "$T/scripts/_node-report-bake-lib.sh"
'
expect_catch "bake unreachable (behind a gate false on a mesh node)" "[bake-reachable]" '
  python3 - "$T/build-orangepi5-stage4.sh" <<"PY"
import sys
p = sys.argv[1]; t = open(p, encoding="utf-8").read()
call = "bake_node_report \"${SYSROOT}\" \"${SHARED_SPECS}\""
end = "|| { err \"node report bake failed (see above)\"; exit 1; }"
assert call in t and end in t
t = t.replace(call, "if ${UNAFFILIATED}; then\n" + call, 1).replace(end, end + "\nfi", 1)
open(p, "w", encoding="utf-8").write(t)
PY
'
expect_catch "bake behind an unrecognised gate (fail-closed)" "[bake-reachable]" '
  python3 - "$T/build-jetson-stage4.sh" <<"PY"
import sys
p = sys.argv[1]; t = open(p, encoding="utf-8").read()
call = "bake_node_report \"${SYSROOT}\" \"${SHARED_SPECS}\""
end = "|| { err \"node report bake failed (see above)\"; exit 1; }"
t = t.replace(call, "if [ \"${BOARD}\" = \"none\" ]; then\n" + call, 1).replace(end, end + "\nfi", 1)
open(p, "w", encoding="utf-8").write(t)
PY
'
expect_catch "a builder that never calls the bake" "[bake-reachable]" '
  python3 - "$T/build-x86-host-stage4.sh" <<"PY"
import sys
p = sys.argv[1]; t = open(p, encoding="utf-8").read()
call = "bake_node_report \"${SYSROOT}\" \"${SHARED_SPECS}\" \\\n    || { err \"node report bake failed (see above)\"; exit 1; }\n"
assert call in t
open(p, "w", encoding="utf-8").write(t.replace(call, "", 1))
PY
'
expect_catch "provision no longer runs the self-report" "[enable-effect]" '
  sed -i "s#^        /usr/sbin/hugmesh-device-enrollment-report 2>/dev/null || true#        : #" "$T/specs/etc/keys-provision/provision.sh"
  ! grep -q "^        /usr/sbin/hugmesh-device-enrollment-report 2>/dev/null" "$T/specs/etc/keys-provision/provision.sh"
'
expect_catch "provision writes a node.env key the token helper does not read" "[enable-effect]" '
  sed -i "s#echo \"NODE_REPORT_CLIENT_ID=\${cid}\"#echo \"NODE_REPORT_CLIENTID=\${cid}\"#" "$T/specs/etc/keys-provision/provision.sh"
  grep -q "NODE_REPORT_CLIENTID=" "$T/specs/etc/keys-provision/provision.sh"
'

echo
echo "node-report bake: positive PASS, negative controls ${NEG_P} passed, ${NEG_F} failed"
[ "${NEG_F}" -eq 0 ]
