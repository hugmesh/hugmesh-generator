#!/usr/bin/env bash
# Runs before the app, on every start. Open WebUI makes the FIRST account an administrator, whatever
# role the platform's sign-in reports, so on an empty volume this makes that account itself: an
# inert owner whose random password is thrown away, in an app that has no password sign-in.
#
# Sign-up has to be on for that one call. The app listens on this pod's loopback only while it is,
# and the real app starts afterwards with sign-up off.
set -euo pipefail
cd /app/backend
export HOST=127.0.0.1 PORT=8081 ENABLE_SIGNUP=true ENABLE_LOGIN_FORM=true ENABLE_PASSWORD_AUTH=true
bash start.sh >/tmp/seed.log 2>&1 &
app=$!
python3 - <<'PY' || { tail -20 /tmp/seed.log >&2; exit 1; }
import json, secrets, sys, time, urllib.error, urllib.request

URL = "http://127.0.0.1:8081"


def call(path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(URL + path, data, {"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=30) as answer:
        return json.load(answer)


for _ in range(180):
    try:
        call("/health")
        break
    except (urllib.error.URLError, OSError, ValueError):
        time.sleep(2)
else:
    sys.exit("assistant: the app did not start")
if call("/api/config").get("onboarding"):
    made = call("/api/v1/auths/signup", {"name": "Assistant owner (inert)",
                                         "email": "assistant-owner@members.invalid",
                                         "password": secrets.token_urlsafe(36)})
    if made.get("role") != "admin":
        sys.exit("assistant: the first account is not the owner")
    print("assistant: made the inert owner account")
else:
    print("assistant: the app already has its owner account")
PY
kill "${app}"; wait "${app}" || true
