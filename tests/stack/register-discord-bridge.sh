#!/usr/bin/env bash
# Tell the stack's tuwunel about the Discord bridge appservice (once; it is kept in tuwunel's database).
# tuwunel has no file or API for this: its only way is the admin command `appservices register`, which this
# runs at startup of a short-lived copy that shares the server's data volume, so the real server is stopped for
# about half a minute. Reads the appservice pair from DISCORD_BRIDGE_AS_TOKEN / DISCORD_BRIDGE_HS_TOKEN and
# never prints them. Run it again after an update: the old registration is replaced.
#   DISCORD_BRIDGE_AS_TOKEN=... DISCORD_BRIDGE_HS_TOKEN=... tests/stack/register-discord-bridge.sh
set -euo pipefail
PROJECT="${COMPOSE_PROJECT_NAME:-hugmesh-local}"
SERVER="${PROJECT}-tuwunel-1"
VOLUME="${PROJECT}_tuwunel"
: "${DISCORD_BRIDGE_AS_TOKEN:?set DISCORD_BRIDGE_AS_TOKEN}" "${DISCORD_BRIDGE_HS_TOKEN:?set DISCORD_BRIDGE_HS_TOKEN}"
docker inspect "$SERVER" >/dev/null
ENVF="$(mktemp)"; trap 'rm -f "$ENVF"; docker rm -f tuwunel-register >/dev/null 2>&1 || true' EXIT
chmod 600 "$ENVF"
docker inspect "$SERVER" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep -v '^PATH=' > "$ENVF"
IMAGE="$(docker inspect "$SERVER" --format '{{.Config.Image}}')"
REG="id: hugmesh-discord-bridge
url: \"http://hugmesh-discord-bridge:8080\"
as_token: \"${DISCORD_BRIDGE_AS_TOKEN}\"
hs_token: \"${DISCORD_BRIDGE_HS_TOKEN}\"
sender_localpart: \"discordbridge\"
rate_limited: false
namespaces:
  users:
    - exclusive: true
      regex: \"@discord_[0-9]+:.*\"
  aliases: []
  rooms: []"
docker stop "$SERVER" >/dev/null
# tuwunel does not write over a registration, so the old one goes first; there is none the first time (errors ignored).
docker run -d --name tuwunel-register --env-file "$ENVF" -e TUWUNEL_ADMIN_EXECUTE_ERRORS_IGNORE=true \
  -v "$VOLUME:/var/lib/tuwunel" "$IMAGE" --execute "appservices unregister hugmesh-discord-bridge" \
  --execute "$(printf 'appservices register\n```\n%s\n```' "$REG")" >/dev/null
for _ in $(seq 1 60); do
  docker logs tuwunel-register 2>&1 | grep 'Appservice registered' >/dev/null && { echo "registered"; break; }
  sleep 1
done
docker logs tuwunel-register 2>&1 | grep 'Appservice registered' >/dev/null || { echo "registration was not confirmed" >&2; docker start "$SERVER" >/dev/null; exit 1; }
docker rm -f tuwunel-register >/dev/null
docker start "$SERVER" >/dev/null
