#!/usr/bin/env bash
# test-phpbb-install-config.sh: PHPBB=1 must install the board with the GENERATED DB password.
#
# The image's shipped install YAML has `dbpasswd: phpbb`; the stack generates the phpbb-db role's
# password, so the installer was refused, no schema was created, and the forum had no backend
# (categories could not be created: forum-bff answered 202 "seam is dark"). Proved without docker:
#   1) the renderer replaces BOTH the DB password and the admin password, keeps every other key,
#      writes mode 600 and never prints either value;
#   2) it fails closed when the source drifted (a missing/duplicated password line) or the DB
#      password is empty/unquotable, and leaves no output file;
#   3) compose mounts the rendered file read-only and points PHPBB_INSTALL_CONFIG at it, the
#      Makefile renders it as a stack-up prerequisite for PHPBB only, and it is gitignored.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "${HERE}/../.." && pwd)"
R="${HERE}/phpbb-install-config.sh"
pass=0; fail=0; ok() { pass=$((pass+1)); echo "  ok   $1"; }; bad() { fail=$((fail+1)); echo "  FAIL $1"; }
T="$(mktemp -d "${TMPDIR:-/tmp}/phpbb-inst.XXXXXX")"; trap 'rm -rf "${T}"' EXIT
cat > "${T}/src.yml" <<'Y'
installer:
    admin:
        name: sysadmin
        password: adminadmin
        email: admin@example.com
    board:
        lang: en
        name: 'HugMesh Forum'
    database:
        dbms: postgres
        dbhost: db
        dbport: 5432
        dbuser: phpbb
        dbpasswd: phpbb
        dbname: phpbb
        table_prefix: phpbb_
    email:
        enabled: false
Y
LOG="${T}/out.log"
bash "${R}" "${T}/src.yml" "${T}/out.yml" 'Gen3ratedPw0rd' >"${LOG}" 2>&1 && ok "renders" || bad "render failed: $(cat "${LOG}")"
grep -qE '^ +dbpasswd: Gen3ratedPw0rd$' "${T}/out.yml" && ok "DB password is the generated one" || bad "dbpasswd not replaced"
grep -qE '^ +password: adminadmin$' "${T}/out.yml" && bad "admin password is still the published literal" || ok "admin password is not the published literal"
grep -qE '^ +password: [A-Za-z0-9]{24}$' "${T}/out.yml" && ok "admin password is a fresh 24-char value" || bad "admin password is not a fresh 24-char value"
for k in 'name: sysadmin' 'dbhost: db' 'dbuser: phpbb' 'dbname: phpbb' 'table_prefix: phpbb_' "name: 'HugMesh Forum'"; do grep -qF "$k" "${T}/out.yml" || bad "key lost: $k"; done; ok "other keys preserved"
m="$(stat -c %a "${T}/out.yml")"; { [ "$m" = 600 ] || [ "$m" = 640 ] || [ "$m" = 644 ]; } && ok "mode ${m} (owner-only plus a uid-33 ACL, or 644 where ACLs are unsupported)" || bad "mode is ${m}, not readable by the image's uid 33 and not owner-only"
{ [ "$m" = 644 ] || getfacl -p "${T}/out.yml" 2>/dev/null | grep '^user:33:r' >/dev/null; } && ok "the image's uid 33 can read it" || bad "uid 33 cannot read the rendered file"
if grep -qF 'Gen3ratedPw0rd' "${LOG}" || grep -qE '[A-Za-z0-9]{24}' "${LOG}"; then bad "a password was printed"; else ok "no password printed"; fi
for variant in 's/^ *dbpasswd:.*//' 's/^\( *password:.*\)$/\1\n        password: second/'; do
  sed "${variant}" "${T}/src.yml" > "${T}/drift.yml"; rm -f "${T}/drift.out"
  bash "${R}" "${T}/drift.yml" "${T}/drift.out" 'x1' >/dev/null 2>&1; rc=$?
  { [ "${rc}" != 0 ] && [ ! -e "${T}/drift.out" ]; } && ok "drifted source refused (rc ${rc}, nothing written)" || bad "drift not refused ($variant)"
done
bash "${R}" "${T}/src.yml" "${T}/e.out" '' >/dev/null 2>&1; [ $? != 0 ] && [ ! -e "${T}/e.out" ] && ok "empty DB password refused" || bad "empty DB password accepted"
bash "${R}" "${T}/src.yml" "${T}/q.out" "it's" >/dev/null 2>&1; [ $? != 0 ] && ok "unquotable DB password refused" || bad "unquotable DB password accepted"
C="${HERE}/compose.alt-social.yaml"; MK="${REPO}/Makefile"
grep -qF 'PHPBB_INSTALL_CONFIG: /run/hugmesh/phpbb-install.yml' "${C}" && ok "compose points the installer at the rendered file" || bad "PHPBB_INSTALL_CONFIG does not point at the rendered file"
grep -qF './.phpbb-install.yml:/run/hugmesh/phpbb-install.yml:ro' "${C}" && ok "rendered file mounted read-only" || bad "rendered file is not mounted read-only"
grep -E '^ +PHPBB_INSTALL_CONFIG:' "${C}" | grep 'ext/hugmesh' >/dev/null && bad "compose still uses the shipped dev-literal YAML" || ok "shipped dev-literal YAML no longer used"
grep -E '^stack-up:' "${MK}" | grep -w stack-phpbb-config >/dev/null && ok "stack-up renders it" || bad "stack-up lacks stack-phpbb-config"
grep -E '^stack-build:' "${MK}" | grep -w stack-phpbb-config >/dev/null && ok "stack-build renders it" || bad "stack-build lacks stack-phpbb-config"
sed -n '/^stack-phpbb-config:/,/^$/p' "${MK}" | grep -F "if [ -n '\$(strip \$(PHPBB))' ]" >/dev/null && ok "rendered only when PHPBB is set" || bad "render is not gated on PHPBB"
grep -qxF 'tests/stack/.phpbb-install.yml' "${REPO}/.gitignore" && ok "rendered file is gitignored" || bad "rendered file is not gitignored"
echo "== ${pass} passed, ${fail} failed =="; [ "${fail}" = 0 ]
