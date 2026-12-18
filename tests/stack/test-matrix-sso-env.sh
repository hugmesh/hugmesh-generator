#!/usr/bin/env bash
# test-matrix-sso-env.sh — the compose wiring for a person's OWN Matrix client's single sign-on.
#   * gen-matrix-sso-env.sh prints NOTHING unless a public URL and a client secret are given (an unconfigured stack stays
#     "no SSO"), and otherwise one provider that points tuwunel at user-bff (not Casdoor), with the secret read from the
#     environment, the callback exact, `trusted` linking and the localpart claim;
#   * compose.real.yaml's default for the tuwunel value is `[]` (an EMPTY string is rejected at boot), and user-bff's
#     matrix-sso settings default to dark in compose.local.yaml.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  PASS $*"; }
bad() { fail=$((fail+1)); echo "  FAIL $*"; }
gen="$HERE/gen-matrix-sso-env.sh"

out="$(env -u MATRIX_SSO_PUBLIC_URL -u MATRIX_SSO_CLIENT_SECRET bash "$gen")"
[ -z "$out" ] && ok "unset -> prints nothing" || bad "unset printed: $out"
out="$(MATRIX_SSO_PUBLIC_URL=https://chat.example env -u MATRIX_SSO_CLIENT_SECRET bash "$gen")"
[ -z "$out" ] && ok "no secret -> prints nothing" || bad "no secret printed output"
out="$(MATRIX_SSO_PUBLIC_URL=https://chat.example/ MATRIX_SSO_CLIENT_SECRET=s3cr3t bash "$gen")"
case "$out" in "[{"*"}]") ok "one inline-TOML list";; *) bad "not a list: $out";; esac
for want in 'client_id="app-tuwunel"' 'client_secret="s3cr3t"' 'issuer_url="https://chat.example"' \
    'callback_url="https://chat.example/_matrix/client/unstable/login/sso/callback/app-tuwunel"' \
    'discovery_url="http://hugmesh-user-bff-api:8080/bff/user/matrix-sso/openid-configuration"' \
    'userid_claims=["preferred_username"]' 'trusted=true' 'registration=true'; do
  case "$out" in *"$want"*) ok "has $want";; *) bad "missing $want";; esac
done
case "$out" in *casdoor*|*Casdoor*) bad "mentions Casdoor (the provider is user-bff)";; *) ok "does not point at Casdoor";; esac
grep -q 'ps\b.*MATRIX_SSO_CLIENT_SECRET\|\$1.*secret' "$gen" && bad "secret on argv" || ok "secret comes from the environment"

grep -q 'TUWUNEL_IDENTITY_PROVIDER: ${MATRIX_SSO_IDENTITY_PROVIDER:-\[\]}' "$HERE/compose.real.yaml" \
  && ok "tuwunel default is [] (not empty)" || bad "compose.real.yaml tuwunel default is not []"
grep -q 'APP_MATRIX_SSO_ENABLED: ${MATRIX_SSO_ENABLED:-false}' "$HERE/compose.local.yaml" \
  && ok "user-bff provider ships dark in compose.local.yaml" || bad "user-bff provider not dark by default"

echo; echo "== matrix sso env: $pass passed, $fail failed =="
[ "$fail" -eq 0 ]
