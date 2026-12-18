#!/usr/bin/env bash
# test-stack-restart-policy.sh — every service entry in tests/stack/compose*.yaml states a restart policy.
#
# 2026-12-04: the local stack's containers had restart policy "no" (57 of 77). When earlyoom SIGTERMed
# Cassandra and admin-bff-api under memory pressure (exit 143) nothing brought them back, and the services
# that depend on them stayed broken until someone restarted them by hand. Docker restarts a killed container
# itself under `unless-stopped` (and leaves one the operator stopped alone), so every long-running service
# says so, and a run-to-completion job says `restart: "no"` on purpose. This guard keeps a NEW service from
# silently shipping without the choice.
#
# Proves, with python3 stdlib only (no PyYAML, no docker, no network):
#   (1) every service entry under `services:` of every tests/stack/compose*.yaml (a glob: a new file is
#       covered the day it lands) has a `restart:` key, and the scan saw enough services not to be vacuous;
#   (2) NEGATIVE CONTROL: a fixture service without `restart:` is reported, with its name;
#   (3) POSITIVE CONTROL: the same fixture with a policy, and one with `restart: "no"`, is not reported;
#   (4) MUTATION: deleting one real `restart:` line from a COPY of compose.local.yaml turns the check red.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
STACK="${REPO}/tests/stack"
P=0; F=0
ok()  { echo "  ok   $*"; P=$((P + 1)); }
bad() { echo "  FAIL $*"; F=$((F + 1)); }
command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 not available"; exit 2; }
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT

SCAN="${WORK}/scan.py"
cat > "${SCAN}" <<'PY'
import re, sys
# prints "file:service" for each service entry that has no `restart:` key; last line "N services"
n = 0
for path in sys.argv[1:]:
    top = None; svc = None; has = False
    def flush():
        global n
        if svc is not None:
            n += 1
            if not has: print(f"{path}:{svc}")
            # A key given twice: docker compose refuses the WHOLE file ("mapping key
            # \"restart\" already defined"), and every lane that loads it dies (2026-12-09,
            # compose.games.yaml after two PRs each added the line).
            if has > 1: print(f"{path}:{svc} (restart given {has} times)")
    for ln in open(path).read().split("\n"):
        m = re.match(r'^([A-Za-z_][\w.-]*):', ln)
        if m:
            if top == "services": flush(); svc = None
            top = m.group(1); continue
        if top != "services": continue
        m2 = re.match(r'^  ([A-Za-z0-9_.-]+):\s*(#.*)?$', ln)
        if m2:
            flush(); svc = m2.group(1); has = 0; continue
        if svc is not None and re.match(r'^    restart:\s*\S', ln): has += 1
    if top == "services": flush()
print(f"{n} services")
PY

# (1) the real tree
out="$(python3 "${SCAN}" "${STACK}"/compose*.yaml)"; seen="$(echo "${out}" | tail -1 | awk '{print $1}')"
missing="$(echo "${out}" | sed '$d')"
if [ -z "${missing}" ]; then ok "every service of $(ls "${STACK}"/compose*.yaml | wc -l) compose files states a restart policy"; else bad "services with no restart policy, or one given twice:"; echo "${missing}" | sed 's/^/        /'; fi
[ "${seen:-0}" -ge 60 ] && ok "the scan saw ${seen} services (not vacuous)" || bad "the scan saw only ${seen:-0} services"

# (2) negative control
cat > "${WORK}/neg.yaml" <<'Y'
services:
  web:
    image: x
  db:
    image: y
    restart: unless-stopped
Y
r="$(python3 "${SCAN}" "${WORK}/neg.yaml" | sed '$d')"
[ "${r}" = "${WORK}/neg.yaml:web" ] && ok "negative control: a service without restart is reported by name" || bad "negative control not reported (got '${r}')"

# (3) positive control
cat > "${WORK}/pos.yaml" <<'Y'
services:
  web:
    restart: unless-stopped
    image: x
  job:
    image: z
    restart: "no"
volumes:
  data:
Y
r="$(python3 "${SCAN}" "${WORK}/pos.yaml" | sed '$d')"
[ -z "${r}" ] && ok "positive control: unless-stopped and \"no\" are accepted, volumes are not services" || bad "positive control reported '${r}'"

# (2b) negative control: the policy given twice (compose refuses the whole file)
cat > "${WORK}/dup.yaml" <<'Y'
services:
  db:
    restart: unless-stopped
    image: y
    restart: unless-stopped
Y
r="$(python3 "${SCAN}" "${WORK}/dup.yaml" | sed '$d')"
[ "${r}" = "${WORK}/dup.yaml:db (restart given 2 times)" ] && ok "negative control: a restart key given twice is reported by name" || bad "duplicate restart not reported (got '${r}')"
# (4) mutation on a copy of the real file
cp "${STACK}/compose.local.yaml" "${WORK}/compose.local.yaml"
line="$(grep -n '^    restart: unless-stopped' "${WORK}/compose.local.yaml" | head -1 | cut -d: -f1)"
sed -i "${line}d" "${WORK}/compose.local.yaml"
r="$(python3 "${SCAN}" "${WORK}/compose.local.yaml" | sed '$d')"
[ -n "${r}" ] && ok "mutation: deleting one restart line from a copy of compose.local.yaml is reported" || bad "mutation not detected"

echo "test-stack-restart-policy: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
