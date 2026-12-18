#!/usr/bin/env bash
# Print the MATRIX_SSO_IDENTITY_PROVIDER value (one inline-TOML list, one provider) for the compose tuwunel, so a
# person's OWN Matrix app can sign in through the homeserver's single sign-on. Prints nothing unless the stack names a
# public URL and a client secret, so an unconfigured stack stays "no SSO" (compose then defaults the value to `[]`).
#
# The provider is user-bff's matrix-sso endpoints (hugmesh-user-bff-api), NOT Casdoor: the platform has no browser-facing
# identity page, and user-bff is where the right to connect an own client (ROLE_MATRIX_EXTERNAL_CLIENT, or mod/admin) is
# checked. user-bff must run with the SAME MATRIX_SSO_PUBLIC_URL / MATRIX_SSO_CLIENT_SECRET (compose.local.yaml passes them).
#
#   MATRIX_SSO_PUBLIC_URL      the public base the native client and browser reach, e.g. https://chat.example
#   MATRIX_SSO_CLIENT_SECRET   shared with user-bff; read from the environment, never argv
#   MATRIX_SSO_CLIENT_ID       default app-tuwunel (must match user-bff's app.matrix-sso.client-id)
#   MATRIX_SSO_INTERNAL_URL    where tuwunel reaches user-bff (default http://hugmesh-user-bff-api:8080)
set -euo pipefail
pub="${MATRIX_SSO_PUBLIC_URL:-}"; sec="${MATRIX_SSO_CLIENT_SECRET:-}"
cid="${MATRIX_SSO_CLIENT_ID:-app-tuwunel}"; int="${MATRIX_SSO_INTERNAL_URL:-http://hugmesh-user-bff-api:8080}"
[ -n "$pub" ] && [ -n "$sec" ] || exit 0
pub="${pub%/}"; int="${int%/}"
# discovery names the PUBLIC authorize URL and the INTERNAL token/userinfo URLs, so tuwunel never has to reach the public
# name from inside the network. `preferred_username` is the Matrix localpart user-bff vouches for; `trusted` attaches it
# to the account the site already created for that person; `registration = true` is safe because only user-bff, after its
# own check, can produce a login for the homeserver to accept.
printf '[{brand="Sign in",client_id="%s",client_secret="%s",issuer_url="%s",callback_url="%s/_matrix/client/unstable/login/sso/callback/%s",default=true,discovery_url="%s/bff/user/matrix-sso/openid-configuration",scope=["openid","profile"],userid_claims=["preferred_username"],trusted=true,registration=true}]' \
  "$cid" "$sec" "$pub" "$pub" "$cid" "$int"
