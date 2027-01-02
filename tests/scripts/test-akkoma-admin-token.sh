#!/usr/bin/env bash
# test-akkoma-admin-token.sh — admin-bff's Akkoma admin bearer is minted, stored,
# read and mounted (hugmesh-generator#1644).
#
# THE DEFECT. The admin console's Federation page said "this deployment has no admin
# credential for Akkoma / Mastodon social. Rules you add are stored and apply once
# the credential is in place." It never would be: nothing minted the token, nothing
# wrote the Vault path the akkoma-admin ExternalSecret reads, admin-bff never mapped
# that Secret onto homeserver.admin.akkoma-token, and Akkoma's admin config API (the
# one the adapter writes rules with) refuses every call without
# configurable_from_database.
#
# WHAT THIS PINS (python3 + PyYAML, no docker, no network beyond 127.0.0.1):
#   static  the four links, read from the manifests (akkoma_admin_token_contract.py).
#   behave  the Job's mint.py, extracted from its ConfigMap, run against a fake
#           Akkoma, Vault and pleroma_ctl through every path that matters.
#   mutants each guard is mutated and the suite must go red, so a guard that stays
#           green when its invariant breaks cannot pass for one.
# The real Akkoma half (pleroma_ctl user new in a separate container, the password
# grant, the admin config API with the minted token) is proven by step 9 of
# images/akkoma/smoke-test.sh, which boots the shipped config in the image CI.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
LIB="${REPO}/tests/scripts/akkoma_admin_token_contract.py"
P=0; F=0
ok()  { echo "  PASS $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }

command -v python3 >/dev/null || { echo "FATAL: python3 missing"; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "FATAL: PyYAML missing; refusing to report a pass"; exit 2; }
[ -f "${LIB}" ] || { echo "FATAL: ${LIB} missing"; exit 2; }

WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT

echo "== static: the wiring =="
if out="$(python3 "${LIB}" static "${REPO}")"; then
  printf '%s\n' "${out}"; ok "static checks pass on the tree"
else
  printf '%s\n' "${out}"; bad "static checks fail on the tree"
fi

echo
echo "== behave: mint.py against fakes =="
if out="$(python3 "${LIB}" behave "${REPO}")"; then
  printf '%s\n' "${out}"; ok "behaviour checks pass on the shipped script"
else
  printf '%s\n' "${out}"; bad "behaviour checks fail on the shipped script"
fi

# ── mutants ───────────────────────────────────────────────────────────────────
# extract the shipped script once
python3 - "${REPO}/specs/cluster/manifests/akkoma/admin-token-job.yaml" "${WORK}/mint.py" <<'PY'
import sys, yaml
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("kind") == "ConfigMap" and d["metadata"]["name"] == "akkoma-admin-token-script":
        open(sys.argv[2], "w").write(d["data"]["mint.py"])
PY
[ -s "${WORK}/mint.py" ] || { bad "could not extract mint.py for the mutants"; }

# script_mutant NAME EXPECTED-TAG OLD NEW: replace OLD (must occur) in mint.py, expect a FAIL [TAG].
script_mutant() {
  local name="$1" tag="$2" old="$3" new="$4" m="${WORK}/m.py" out
  python3 - "${WORK}/mint.py" "${m}" "${old}" "${new}" <<'PY' || { bad "mutant '${name}': the text to mutate is gone"; return; }
import sys
s = open(sys.argv[1]).read()
if sys.argv[3] not in s:
    sys.exit(1)
open(sys.argv[2], "w").write(s.replace(sys.argv[3], sys.argv[4], 1))
PY
  out="$(python3 "${LIB}" behave "${REPO}" "${m}" 2>&1)"
  if printf '%s\n' "${out}" | grep -aF "FAIL [${tag}]" >/dev/null; then
    ok "mutant '${name}' is caught by [${tag}]"
  else
    bad "mutant '${name}' is NOT caught by [${tag}]"
  fi
}

echo
echo "== mutants: the script =="
script_mutant "take over an account it did not create" taken \
  'raise Stop("an account named %s exists and Vault holds no password' \
  'password = "x"; return 0; raise Stop("an account named %s exists and Vault holds no password'
script_mutant "create the account before storing its password" order \
  'vault_merge(vtok, ctx, {"bot_password": password, "bot_nickname": NICK})' \
  'create_account(password); vault_merge(vtok, ctx, {"bot_password": password, "bot_nickname": NICK})'
script_mutant "re-mint on every run" idempotent \
  'if state == "ok" and not near:' 'if False:'
script_mutant "print secrets unscrubbed" ctl-fail \
  'def scrub(text):' 'def scrub(text):
    return str(text)'
script_mutant "unverified TLS to Vault" no-ca \
  'raise Stop("no Vault CA at %s' 'return None; raise Stop("no Vault CA at %s'
script_mutant "mint with no way to store it" no-vault-token \
  'raise Stop("no Vault token at %s' 'return "none"; raise Stop("no Vault token at %s'
script_mutant "ignore expiry" expiry \
  'near = expires_at > 0 and' 'near = False and'
script_mutant "grant admin without proving ownership" mismatch \
  '    token, expires_at = mint(password)' '    grant_admin()
    token, expires_at = mint(password)'

# static_mutant NAME TAG FILE OLD NEW: mutate a copy of the tree's file, expect FAIL [TAG].
static_mutant() {
  local name="$1" tag="$2" file="$3" old="$4" new="$5" root="${WORK}/root" out
  rm -rf "${root}"
  for f in specs/cluster/manifests/akkoma specs/cluster/manifests/external-secrets \
           specs/cluster/manifests/admin-bff-api specs/cluster/manifests/networkpolicy; do
    mkdir -p "${root}/$(dirname "${f}")"; cp -r "${REPO}/${f}" "${root}/${f}"
  done
  python3 - "${root}/${file}" "${old}" "${new}" <<'PY' || { bad "static mutant '${name}': the text to mutate is gone"; return; }
import sys
s = open(sys.argv[1]).read()
if sys.argv[2] not in s:
    sys.exit(1)
open(sys.argv[1], "w").write(s.replace(sys.argv[2], sys.argv[3], 1))
PY
  out="$(python3 "${LIB}" static "${root}" 2>&1)"
  if printf '%s\n' "${out}" | grep -aF "FAIL [${tag}]" >/dev/null; then
    ok "static mutant '${name}' is caught by [${tag}]"
  else
    bad "static mutant '${name}' is NOT caught by [${tag}]"
  fi
}

echo
echo "== mutants: the wiring =="
static_mutant "admin-bff ref not optional" bff-env specs/cluster/manifests/admin-bff-api/deployment.yaml \
  '{ name: akkoma-admin, key: token, optional: true }' '{ name: akkoma-admin, key: token }'
static_mutant "admin-bff env misnamed" bff-env specs/cluster/manifests/admin-bff-api/deployment.yaml \
  '- name: HOMESERVER_ADMIN_AKKOMA_TOKEN' '- name: HOMESERVER_ADMIN_AKKOMATOKEN'
static_mutant "admin-bff token volume not optional" bff-file specs/cluster/manifests/admin-bff-api/deployment.yaml \
  '            secretName: akkoma-admin
            optional: true' '            secretName: akkoma-admin'
static_mutant "admin-bff token file mounted with subPath" bff-file specs/cluster/manifests/admin-bff-api/deployment.yaml \
  '{ name: akkoma-admin, mountPath: /var/run/secrets/akkoma-admin, readOnly: true }' '{ name: akkoma-admin, mountPath: /var/run/secrets/akkoma-admin/token, subPath: token, readOnly: true }'
static_mutant "admin-bff token file points elsewhere" bff-file specs/cluster/manifests/admin-bff-api/deployment.yaml \
  'value: /var/run/secrets/akkoma-admin/token }' 'value: /var/run/secrets/akkoma-admin/tok }'
static_mutant "ExternalSecret reads another doc" vault-path specs/cluster/manifests/external-secrets/akkoma-externalsecrets.yaml \
  '{ key: hugmesh/akkoma-admin, property: token }' '{ key: hugmesh/akkoma-admin-token, property: token }'
static_mutant "Job left out of the kustomization" rendered specs/cluster/manifests/akkoma/kustomization.yaml \
  '  - admin-token-job.yaml' '#  - admin-token-job.yaml'
static_mutant "netpol forgets the Job (akkoma)" netpol specs/cluster/manifests/networkpolicy/homeserver-isolation.yaml \
  'matchLabels: { app: akkoma-admin-token }' 'matchLabels: { app: akkoma-admin-sync }'
static_mutant "config-db only in a comment" config-db specs/cluster/manifests/akkoma/akkoma.yaml \
  '    config :pleroma, configurable_from_database: true' '    # config :pleroma, configurable_from_database: true'
static_mutant "suspend seam armed" bff-seam specs/cluster/manifests/admin-bff-api/deployment.yaml \
  '            - name: HOMESERVER_ADMIN_AKKOMA_TOKEN' '            - { name: HOMESERVER_ADMIN_ENABLED, value: "true" }
            - name: HOMESERVER_ADMIN_AKKOMA_TOKEN'

echo
echo "== test-akkoma-admin-token: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
