#!/usr/bin/env bash
# home-assistant-connect.sh — give the home BFF its Home Assistant token (optional slug `home`).
#
#   scripts/home-assistant-connect.sh [--context NAME]
#
# A new Home Assistant has no account. The script makes the first one (the owner, with a random
# password), asks Home Assistant for a long-lived token, writes token, username and password to
# Vault at secret/<brand>/home-assistant, waits for the Secret and restarts the BFF.
#
# If Home Assistant already has an owner and Vault has no token, sign in to it yourself, make a
# token under your profile > Security > Long-lived access tokens, and paste it when asked.
#
# Nothing secret is printed or put on a command line. Needs kubectl, and VAULT_TOKEN with write
# access to that path (default: the vault-bootstrap Secret, where the cluster has one).
# Environment: BRAND (hugmesh), VAULT_KV_MOUNT (secret).
set -euo pipefail

BRAND="${BRAND:-hugmesh}"
MOUNT="${VAULT_KV_MOUNT:-secret}"
K=(kubectl)
while [ $# -gt 0 ]; do
  case "$1" in
    --context) K+=(--context "${2:?--context needs a name}"); shift 2 ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
fail() { echo "ERROR: $*" >&2; exit 1; }

HOME_NS="${BRAND}-home"; BACKEND_NS="${BRAND}-backend"; BFF="${BRAND}-home-bff-api"
VPATH="${MOUNT}/${BRAND}/home-assistant"

if [ -z "${VAULT_TOKEN:-}" ]; then
  VAULT_TOKEN="$("${K[@]}" -n vault get secret vault-bootstrap -o jsonpath='{.data.token}' 2>/dev/null | base64 -d || true)"
fi
[ -n "${VAULT_TOKEN}" ] || fail "set VAULT_TOKEN to a token that may write ${VPATH}"

# in_vault COMMAND...: stdin is the Vault token on line one, then whatever the command reads.
in_vault() {
  { printf '%s\n' "${VAULT_TOKEN}"; cat; } | "${K[@]}" -n vault exec -i vault-0 -c vault -- \
    env VAULT_ADDR=https://127.0.0.1:8200 VAULT_SKIP_VERIFY=true \
    sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; exec "$@"' sh "$@"
}

# in_home_assistant MODE: runs inside the Home Assistant pod, because only the BFF may reach its
# port. `setup` prints {"token","username","password"} for a new Home Assistant and exits 3 when
# it already has an owner; `check` reads a token from stdin and exits 0 when it is an
# administrator's (the BFF reads rooms through an administrator-only endpoint).
in_home_assistant() {
  "${K[@]}" -n "${HOME_NS}" exec -i "deploy/${BRAND}-home-assistant" -c home-assistant -- python3 -c '
import asyncio, json, secrets, sys
import aiohttp

URL = "http://127.0.0.1:8123"
CLIENT = URL + "/"


async def setup(http):
    async with http.get(URL + "/api/onboarding") as r:
        steps = {s["step"]: s["done"] for s in await r.json()}
    if steps.get("user", True):
        return 3
    username, password = "hugmesh-owner", secrets.token_urlsafe(24)
    async with http.post(URL + "/api/onboarding/users", json={
            "client_id": CLIENT, "name": "Mesh owner", "username": username,
            "password": password, "language": "en"}) as r:
        r.raise_for_status()
        code = (await r.json())["auth_code"]
    async with http.post(URL + "/auth/token", data={
            "client_id": CLIENT, "grant_type": "authorization_code", "code": code}) as r:
        r.raise_for_status()
        access = (await r.json())["access_token"]
    auth = {"Authorization": "Bearer " + access}
    for step, body in (("core_config", {}), ("analytics", {}),
                       ("integration", {"client_id": CLIENT, "redirect_uri": CLIENT})):
        async with http.post(URL + "/api/onboarding/" + step, json=body, headers=auth) as r:
            if r.status >= 400:
                print("onboarding step", step, "answered", r.status, file=sys.stderr)
    async with http.ws_connect(URL + "/api/websocket") as ws:
        await ws.receive_json()
        await ws.send_json({"type": "auth", "access_token": access})
        if (await ws.receive_json())["type"] != "auth_ok":
            raise SystemExit("Home Assistant refused its own sign-in")
        await ws.send_json({"id": 1, "type": "auth/long_lived_access_token",
                            "client_name": "home-bff", "lifespan": 3650})
        answer = await ws.receive_json()
    if not answer.get("success"):
        raise SystemExit("Home Assistant did not make a token")
    json.dump({"token": answer["result"], "username": username, "password": password}, sys.stdout)
    return 0


async def check(http):
    token = sys.stdin.read().strip()
    async with http.post(URL + "/api/template", json={"template": "{{ areas() | count }}"},
                         headers={"Authorization": "Bearer " + token}) as r:
        return 0 if r.status == 200 else 4


async def main():
    async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=60)) as http:
        return await {"setup": setup, "check": check}[sys.argv[1]](http)


sys.exit(asyncio.run(main()))
' "$1"
}

"${K[@]}" -n "${HOME_NS}" rollout status "deploy/${BRAND}-home-assistant" --timeout=300s >/dev/null \
  || fail "Home Assistant is not running; is the home service switched on for this mesh?"

rc=0
doc="$(in_home_assistant setup </dev/null)" || rc=$?
case "${rc}" in
  0) echo "==> Home Assistant is set up; its owner account is in Vault at ${VPATH}" ;;
  3) # Set up before. A working token in Vault only needs the restart below.
     token="$(in_vault vault kv get -field=token "${VPATH}" </dev/null 2>/dev/null || true)"
     if [ -n "${token}" ] && printf '%s' "${token}" | in_home_assistant check; then
       echo "==> the token in Vault works"; doc=""
     else
       read -rsp "Long-lived access token of a Home Assistant administrator: " token; echo
       printf '%s' "${token}" | in_home_assistant check \
         || fail "Home Assistant does not accept that token as an administrator's"
       doc="$(printf '%s' "${token}" | python3 -c 'import json,sys; print(json.dumps({"token": sys.stdin.read()}))')"
     fi ;;
  *) fail "Home Assistant could not be set up" ;;
esac
if [ -n "${doc}" ]; then
  if ! printf '%s' "${doc}" | in_vault vault kv put "${VPATH}" - >/dev/null; then
    [ "${rc}" -eq 0 ] || fail "Vault did not take the token"
    # The owner exists now and this is the only copy of its password.
    umask 077; keep="$(mktemp "${HOME}/home-assistant-owner.XXXXXX.json")"; printf '%s' "${doc}" >"${keep}"
    fail "Vault did not take the token. The new owner account is saved in ${keep}: put it in Vault at ${VPATH}, then delete the file"
  fi
fi

# Ready may still be true from the last sync, so wait for a sync that is newer than this request.
synced_at() {
  "${K[@]}" -n "${BACKEND_NS}" get externalsecret home-assistant-token \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.refreshTime}'
}
before="$(synced_at)"; now="${before}"
sleep 1  # refreshTime counts whole seconds
"${K[@]}" -n "${BACKEND_NS}" annotate externalsecret home-assistant-token "force-sync=$(date +%s)" --overwrite >/dev/null
for _ in $(seq 60); do
  now="$(synced_at)"
  if [ "${now}" != "${before}" ] && [ "${now%% *}" = True ]; then break; fi
  sleep 2
done
{ [ "${now}" != "${before}" ] && [ "${now%% *}" = True ]; } \
  || fail "the cluster did not read ${VPATH}; look at externalsecret/home-assistant-token in ${BACKEND_NS}"
"${K[@]}" -n "${BACKEND_NS}" rollout restart "deploy/${BFF}" >/dev/null
"${K[@]}" -n "${BACKEND_NS}" rollout status "deploy/${BFF}" --timeout=300s >/dev/null \
  || fail "${BFF} did not come back; see its log"
echo "==> connected: the home app can read rooms now"
echo "    add rooms and building labels in Home Assistant itself: scripts/home-assistant-open.sh"
