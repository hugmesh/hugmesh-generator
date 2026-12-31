#!/usr/bin/env bash
# A bridge that is recreated gets a new address. tuwunel must follow it: with its DNS cache on, it kept sending chat
# messages to the container that had taken the old address, and nothing reached Discord. This runs the tuwunel image
# and the DNS settings of compose.real.yaml against stand-in bridges, and proves that the test sees the fault when
# the setting is taken away. Needs docker; about 40 seconds.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
IMAGE="$(sed -n 's/^ *image: \(ghcr.io\/matrix-construct\/tuwunel:[^ ]*\).*/\1/p' compose.real.yaml | head -1)"
mapfile -t DNS < <(sed -n 's/^ *\(TUWUNEL_DNS_[A-Z_]*\): *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1=\2/p' compose.real.yaml)
[ -n "$IMAGE" ] && [ "${#DNS[@]}" -gt 0 ] || { echo "FAIL no tuwunel image or DNS setting in compose.real.yaml"; exit 1; }
T="$(mktemp -d)"; P="bridge-moves-$$"
trap 'docker ps -aq --filter "name=^$P-" | xargs -r docker rm -f >/dev/null 2>&1 || true
      docker network ls -q --filter "name=^$P-" | xargs -r docker network rm >/dev/null 2>&1 || true; rm -rf "$T"' EXIT
mkdir "$T/as"
printf '%s\n' 'id: b' 'url: "http://brg:8080"' 'as_token: "ast"' 'hs_token: "hst"' 'sender_localpart: "brg"' \
  'rate_limited: false' 'namespaces: { users: [], aliases: [], rooms: [] }' > "$T/as/b.yaml"
cat > "$T/s.py" <<'PY'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_PUT(s):
        s.rfile.read(int(s.headers.get("Content-Length", 0)))
        s.send_response(200); s.send_header("Content-Length", "2"); s.end_headers(); s.wfile.write(b"{}")
        print("GOT", flush=True)
http.server.ThreadingHTTPServer(("", 8080), H).serve_forever()
PY
cat > "$T/c.py" <<'PY'
import json, sys, urllib.request as u
r = u.Request(f"http://hs:8008/_matrix/client/v3{sys.argv[2]}", method=sys.argv[1],
              data=json.dumps({"name": "x", "msgtype": "m.text", "body": "x"}).encode(),
              headers={"Authorization": "Bearer ast", "Content-Type": "application/json"})
print(json.load(u.urlopen(r, timeout=8)).get("room_id", "sent"))
PY
chmod -R a+rX "$T"

round() {  # round NAME [setting...]: prints "<messages the new bridge got> <messages the stranger got>"
  local n="$P-$1" room="" e=() s; shift
  for s in "$@"; do e+=(-e "$s"); done
  docker network create "$n" >/dev/null
  py() { docker run -d --name "$n-$1" --network "$n" ${2:+--network-alias "$2"} -v "$T:/t:ro" python:3.13-alpine python /t/s.py >/dev/null; }
  got() { docker logs "$n-$1" 2>&1 | grep -c GOT || true; }
  py old brg
  docker run -d --name "$n-hs" --network "$n" --network-alias hs --tmpfs /db -v "$T/as:/as:ro" -e TUWUNEL_SERVER_NAME=t.test \
    -e TUWUNEL_DATABASE_PATH=/db -e TUWUNEL_ADDRESS=0.0.0.0 -e TUWUNEL_PORT=8008 -e TUWUNEL_APPSERVICE_DIR=/as "${e[@]}" "$IMAGE" >/dev/null
  for _ in $(seq 1 30); do room="$(docker exec "$n-old" python /t/c.py POST /createRoom 2>/dev/null)" && break; sleep 1; done
  for _ in $(seq 1 15); do [ "$(got old)" -gt 0 ] && break; sleep 1; done
  [ "$(got old)" -gt 0 ] || { echo "the first bridge never got a message" >&2; return 1; }
  docker rm -f "$n-old" >/dev/null
  py stranger; py new brg; sleep 2          # the stranger takes the old address
  for m in 1 2 3; do docker exec "$n-new" python /t/c.py PUT "/rooms/$room/send/m.room.message/m$m" >/dev/null; sleep 3; done
  echo "$(got new) $(got stranger)"
}
docker pull -q python:3.13-alpine >/dev/null; docker pull -q "$IMAGE" >/dev/null
round with "${DNS[@]}" > "$T/with" & a=$!
round without > "$T/without" & b=$!
rc=0; wait $a || rc=1; wait $b || rc=1; [ "$rc" = 0 ] || { echo "FAIL a round did not run"; exit 1; }
read -r new stranger < "$T/with"
if [ "$new" -gt 0 ] && [ "$stranger" = 0 ]; then echo "PASS with ${DNS[*]} the new bridge gets the messages ($new)"
else echo "FAIL with ${DNS[*]}: the new bridge got $new, a stranger got $stranger"; rc=1; fi
read -r new stranger < "$T/without"
if [ "$new" = 0 ] && [ "$stranger" -gt 0 ]; then echo "PASS control: without it they go to a stranger ($stranger)"
else echo "FAIL control: without the setting the new bridge got $new and a stranger $stranger, so this test proves nothing"; rc=1; fi
exit $rc
