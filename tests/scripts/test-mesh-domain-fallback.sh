#!/usr/bin/env bash
# test-mesh-domain-fallback.sh — the fallback domain follows the brand name; only the
# testing brand keeps hugmesh.net (operator decision 30, hugmesh-generator#347).
set -uo pipefail
cd "$(dirname "$0")/../.."
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  PASS $1"; }
bad() { fail=$((fail+1)); echo "  FAIL $1"; }

# Studio: one resolver, brand-derived.
out=$(cd studio && python3 -c "
from hugmesh_studio.core import mesh_domain as m
print(m.default_domain_for('acme'), m.default_domain_for('hugmesh'), m.default_domain_for(''))" 2>&1)
[ "$out" = "acme.net hugmesh.net hugmesh.net" ] && ok "mesh_domain.default_domain_for follows the brand" || bad "mesh_domain: got '$out'"

# Makefile: STACK_HUGMESH_DOMAIN falls back to <BRAND>.net before the test default.
grep -q 'STACK_HUGMESH_DOMAIN := .*BRAND.*\.net' Makefile && ok "Makefile fallback is brand-aware" || bad "Makefile STACK_HUGMESH_DOMAIN is not brand-aware"

# The secret and keystore generators agree with each other (decision 38: writer = reader).
grep -q '"${BRAND}" != "hugmesh"' scripts/gen-cluster-secrets.sh && ok "gen-cluster-secrets derives <brand>.net" || bad "gen-cluster-secrets is not brand-aware"
grep -q 'CLUSTER_DOMAIN:-${BRAND}.net' scripts/gen-keystores.sh && ok "gen-keystores derives <brand>.net" || bad "gen-keystores is not brand-aware"

# Behaviour of the derivation line itself, extracted and run for two brands.
line=$(grep -F 'if [ -z "${CLUSTER_DOMAIN:-}" ]' scripts/gen-cluster-secrets.sh | head -1)
for b in acme hugmesh; do
  got=$(BRAND=$b CLUSTER_DOMAIN= LINE="$line" bash -c 'eval "$LINE"; CLUSTER_DOMAIN="${CLUSTER_DOMAIN:-hugmesh.net}"; echo "$CLUSTER_DOMAIN"')
  want="$b.net"; [ "$got" = "$want" ] && ok "gen-cluster-secrets default for $b is $want" || bad "gen-cluster-secrets default for $b: '$got' (want $want)"
done
# The x86 and rpi5 builders: the default follows --brand, an explicit domain never moves.
for b in build-x86-host-stage4.sh build-rpi5-stage4.sh; do
  for case in "|hugmesh.net" "--brand acme|acme.net" "--brand acme --cluster-domain hugmesh.net|hugmesh.net" "--brand acme --cluster-domain x.org|x.org"; do
    args=${case%|*}; want=${case#*|}
    # shellcheck disable=SC2086
    got=$(bash "$b" --print-plan $args 2>/dev/null | sed -n 's/^PLAN_CLUSTER_DOMAIN=//p' | head -1)
    [ "$got" = "$want" ] && ok "$b [$args] -> $want" || bad "$b [$args]: '$got' (want $want)"
  done
done
echo "== mesh domain fallback: $pass passed, $fail failed =="
[ "$fail" -eq 0 ] || exit 1
