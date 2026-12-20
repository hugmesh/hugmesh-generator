#!/usr/bin/env bash
# test-node-agent-logrotate.sh — the node agents' cron logs are rotated (#752).
#
# Every hugmesh agent that cron runs appends to /var/log/hugmesh-<agent>.log, several
# every minute, and no image shipped logrotate. The fix (operator's pick, 3A on
# #752): app-admin/logrotate in every platform's package list, the config
# specs/etc/logrotate.d/hugmesh-node-agents, and the hourly
# specs/etc/cron.d/hugmesh-logrotate, both installed by every builder (all ten
# bake the cron-run agents).
#
#   A. every specs-*/portage/packages.list requests app-admin/logrotate
#   B. each builder's logrotate lines, EXECUTED against a sandbox sysroot, install
#      the config and the cron entry byte for byte, mode 0644
#   C. the cron entry: exactly one, hourly, as root, its own state file under
#      /var/lib/hugmesh, and the config path the builders install
#   D. the config's glob covers EVERY log a specs/etc/cron.d entry appends to, and
#      it carries maxsize, rotate, copytruncate and missingok
#   E. negative controls: the D checker goes red on a narrowed glob and on a cron
#      log outside it
#   F. (when logrotate is installed) the real logrotate, run on the config with
#      only its path moved into a sandbox: a log over maxsize is rotated and
#      truncated, a small one is left alone, a second run changes nothing more
# Static apart from F; no network, no root.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CONF="${REPO}/specs/etc/logrotate.d/hugmesh-node-agents"
CRON="${REPO}/specs/etc/cron.d/hugmesh-logrotate"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/node-logrotate.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }

echo "== A. package lists =="
n_pl=0
for pl in $(cd "${REPO}" && ls specs-*/portage/packages.list); do
    n_pl=$((n_pl + 1))
    if grep -qx 'app-admin/logrotate' "${REPO}/${pl}"; then
        ok "A ${pl} requests app-admin/logrotate"
    else
        bad "A ${pl} does not request app-admin/logrotate"
    fi
done

[ "${n_pl}" -ge 10 ] && ok "A ${n_pl} package lists checked" || bad "A only ${n_pl} package lists found"

echo "== B. builder lines, executed =="
n_b=0
for B in $(cd "${REPO}" && ls build-*-stage4.sh); do
    n_b=$((n_b + 1))
    lines="$(grep -aE '^(mkdir -p "\$\{SYSROOT\}/etc/logrotate\.d"|cp "\$\{SHARED_SPECS\}/etc/(logrotate\.d/hugmesh-node-agents|cron\.d/hugmesh-logrotate)")' "${REPO}/${B}")"
    [ "$(printf '%s\n' "${lines}" | grep -c .)" -eq 3 ] || { bad "B ${B}: expected 3 logrotate lines, found: ${lines:-none}"; continue; }
    SB="${WORK}/sb-${B}"; mkdir -p "${SB}"
    # copy from 0600 sources: a passing mode proves the builder's own chmod
    SS="${WORK}/ss-${B}"; mkdir -p "${SS}/etc/logrotate.d" "${SS}/etc/cron.d"
    cp "${CONF}" "${SS}/etc/logrotate.d/"; cp "${CRON}" "${SS}/etc/cron.d/"; chmod 0600 "${SS}"/etc/*/*
    ( SHARED_SPECS="${SS}"; SYSROOT="${SB}"; eval "${lines}" ) >/dev/null 2>&1
    if cmp -s "${SB}/etc/logrotate.d/hugmesh-node-agents" "${CONF}" && cmp -s "${SB}/etc/cron.d/hugmesh-logrotate" "${CRON}" \
       && [ "$(stat -c %a "${SB}/etc/logrotate.d/hugmesh-node-agents")" = 644 ] && [ "$(stat -c %a "${SB}/etc/cron.d/hugmesh-logrotate")" = 644 ] \
       && [ -d "${SB}/var/lib/hugmesh" ]; then
        ok "B ${B}: installs the config and the cron entry byte for byte, 0644, and the state dir"
    else
        bad "B ${B}: executed lines did not install both files at 0644"; printf '%s\n' "${lines}" | sed 's/^/      | /'
    fi
done

[ "${n_b}" -ge 10 ] && ok "B ${n_b} builders checked" || bad "B only ${n_b} builders found"

echo "== C. the cron entry =="
entries="$(grep -v '^[[:space:]]*#' "${CRON}" | grep -v '^[[:space:]]*$')"
[ "$(printf '%s\n' "${entries}" | grep -c .)" -eq 1 ] && ok "C exactly one cron entry" || bad "C entries: ${entries}"
read -r mi ho dm mo dw user cmd rest <<<"${entries}"
[[ "${mi}" =~ ^[0-9]+$ ]] && [ "${ho} ${dm} ${mo} ${dw}" = '* * * *' ] && ok "C hourly (minute ${mi})" || bad "C schedule '${mi} ${ho} ${dm} ${mo} ${dw}' is not hourly"
[ "${user}" = root ] && [ "${cmd}" = /usr/sbin/logrotate ] && ok "C runs /usr/sbin/logrotate as root" || bad "C user/cmd '${user} ${cmd}'"
grep -qE -- '--state /var/lib/hugmesh/[^ ]+' <<<"${rest}" && ok "C its own state file under /var/lib/hugmesh" || bad "C no --state under /var/lib/hugmesh: ${rest}"
grep -qE '(^| )/etc/logrotate\.d/hugmesh-node-agents( |$)' <<<"${rest}" && ok "C rotates only the installed node-agents config" || bad "C config path: ${rest}"

echo "== D. the config =="
check_conf() {  # CONF CRON_DIR -> prints the first problem, rc 1; rc 0 when clean
    local conf="$1" crondir="$2" glob log f
    glob="$(grep -aE '^/var/log/[^ ]+ *\{' "${conf}" | head -1 | awk '{print $1}')"
    [ -n "${glob}" ] || { echo "no /var/log/... { stanza"; return 1; }
    for f in "${crondir}"/*; do
        for log in $(grep -v '^[[:space:]]*#' "${f}" | grep -oE '>> */var/log/[A-Za-z0-9._-]+' | sed 's/^>> *//'); do
            # shellcheck disable=SC2053  # glob match on purpose
            [[ "${log}" == ${glob} ]] || { echo "${log} (from $(basename "${f}")) is outside ${glob}"; return 1; }
        done
    done
    for kw in 'maxsize ' 'rotate ' copytruncate missingok; do
        grep -aqE "^[[:space:]]+${kw}" "${conf}" || { echo "no ${kw} directive"; return 1; }
    done
    return 0
}
n="$(cat "${REPO}"/specs/etc/cron.d/* | grep -v '^[[:space:]]*#' | grep -oE '>> */var/log/hugmesh-[A-Za-z0-9._-]+' | sort -u | grep -c .)"
if out="$(check_conf "${CONF}" "${REPO}/specs/etc/cron.d")"; then
    ok "D the config's glob covers every log the ${n} cron-logged agents append to, with maxsize/rotate/copytruncate/missingok"
else
    bad "D ${out}"
fi

echo "== E. negative controls =="
sed 's#^/var/log/hugmesh-\*\.log#/var/log/hugmesh-tor-*.log#' "${CONF}" > "${WORK}/narrow.conf"
out="$(check_conf "${WORK}/narrow.conf" "${REPO}/specs/etc/cron.d")" && bad "E a glob narrowed to hugmesh-tor-*.log stayed green" || ok "E a narrowed glob is caught (${out})"
mkdir -p "${WORK}/cron2"; cp "${REPO}"/specs/etc/cron.d/* "${WORK}/cron2/"
echo '* * * * * root /usr/sbin/x >> /var/log/other-agent.log 2>&1' > "${WORK}/cron2/zz-other"
out="$(check_conf "${CONF}" "${WORK}/cron2")" && bad "E a cron log outside the glob stayed green" || ok "E a cron log outside the glob is caught (${out})"
grep -v copytruncate "${CONF}" > "${WORK}/nocopy.conf"
out="$(check_conf "${WORK}/nocopy.conf" "${REPO}/specs/etc/cron.d")" && bad "E dropping copytruncate stayed green" || ok "E dropping copytruncate is caught (${out})"

echo "== F. the real logrotate =="
if command -v logrotate >/dev/null 2>&1; then
    L="${WORK}/log"; mkdir -p "${L}"
    sed -e "s#^/var/log/#${L}/#" -e '/^[[:space:]]*su /d' "${CONF}" > "${WORK}/f.conf"
    head -c $((6 * 1024 * 1024)) /dev/zero | tr '\0' 'x' > "${L}/hugmesh-tor-export-sync.log"
    echo small > "${L}/hugmesh-policy-sync.log"
    logrotate --state "${WORK}/f.status" "${WORK}/f.conf" 2>"${WORK}/f.err"; rc=$?
    if [ "${rc}" -eq 0 ] && [ -s "${L}/hugmesh-tor-export-sync.log.1" ] && [ ! -s "${L}/hugmesh-tor-export-sync.log" ] \
       && [ -e "${L}/hugmesh-tor-export-sync.log" ]; then
        ok "F a log over maxsize is rotated to .1 and truncated in place (copytruncate)"
    else
        bad "F rotation over maxsize (rc=${rc}): $(ls "${L}" | tr '\n' ' ') $(cat "${WORK}/f.err")"
    fi
    [ "$(cat "${L}/hugmesh-policy-sync.log")" = small ] && [ ! -e "${L}/hugmesh-policy-sync.log.1" ] \
        && ok "F a small log is left alone" || bad "F the small log was touched: $(ls "${L}" | tr '\n' ' ')"
    before="$(ls "${L}" | tr '\n' ' ')"
    logrotate --state "${WORK}/f.status" "${WORK}/f.conf" 2>>"${WORK}/f.err"
    [ "$(ls "${L}" | tr '\n' ' ')" = "${before}" ] && ok "F a second run in the same hour changes nothing" || bad "F second run: ${before} -> $(ls "${L}" | tr '\n' ' ')"
else
    echo "  SKIP F logrotate is not installed here; the static checks above still ran"
fi

echo
echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
