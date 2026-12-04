#!/usr/bin/env bash
# Create the app's first account (needs the app started with OPEN_WEBUI_ENABLE_SIGNUP=true for this one call) so that no member can be it. Open WebUI makes the FIRST account an admin and that rule
# beats the role the platform provider reports, so without this the first member to sign in would administer the app.
#
# The account is inert: the app's password sign-in is switched off (compose.open-webui.yaml), so the generated password
# below opens nothing. It is written to a mode-600 file outside the repo only so an operator can find it; it is never
# printed. Re-running is safe: nothing happens once the app has any account.
#
#   OPEN_WEBUI_URL   where the app listens for this script (default http://127.0.0.1:3010)
#   OPEN_WEBUI_ADMIN_FILE   where the password goes (default ~/.local/share/hugmesh-local-only/open-webui-seed-admin)
set -euo pipefail
url="${OPEN_WEBUI_URL:-http://127.0.0.1:3010}"; url="${url%/}"
out="${OPEN_WEBUI_ADMIN_FILE:-$HOME/.local/share/hugmesh-local-only/open-webui-seed-admin}"
for _ in $(seq 1 60); do curl -fsS -m 5 "$url/health" >/dev/null 2>&1 && break; sleep 5; done
curl -fsS -m 5 "$url/health" >/dev/null || { echo "open-webui-seed-admin: the app is not answering at $url" >&2; exit 1; }
if [ "$(curl -fsS -m 10 "$url/api/config" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("onboarding"))')" != "True" ]; then
  echo "open-webui-seed-admin: the app already has an account; nothing to do"; exit 0
fi
umask 077; mkdir -p "$(dirname "$out")"
pw="$(head -c 36 /dev/urandom | base64 | tr -d '=+/\n')"
body="$(python3 -c 'import json,sys;print(json.dumps({"name":"Assistant owner (inert)","email":"assistant-owner@members.invalid","password":sys.argv[1]}))' "$pw")"
code="$(curl -sS -m 20 -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "$body" "$url/api/v1/auths/signup")"
if [ "$code" = 200 ]; then printf 'email=assistant-owner@members.invalid\npassword=%s\n' "$pw" > "$out"; chmod 600 "$out"; echo "open-webui-seed-admin: created the inert owner account"; elif [ "$code" = 403 ]; then
  echo "open-webui-seed-admin: the app has signup switched off, which is the normal state; to seed a NEW volume:" >&2
  echo "  1. recreate the app with OPEN_WEBUI_ENABLE_SIGNUP=true   2. run this script   3. recreate it again WITHOUT that variable" >&2
  exit 2
else echo "open-webui-seed-admin: signup answered $code" >&2; exit 1; fi
