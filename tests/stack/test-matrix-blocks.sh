#!/usr/bin/env bash
# test-matrix-blocks.sh: a Docker mesh applies the Matrix server blocks (hugmesh-generator#1644).
# Runs the shipped matrix-blocks/run.sh with a stand-in tuwunel and stand-in services, and checks: the config file
# exists before tuwunel starts; both lists end up in it, exact and escaped; tuwunel is told to reload only when the
# list changed; bad names and the mesh's own server are refused with a reason; admin-bff hears what is live; an
# outage lifts nothing; no secret reaches tuwunel; the container stops when tuwunel does. Also the compose wiring.
# No docker, no network.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "$HERE/../.." && pwd)"
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "  PASS $*"; }
bad() { fail=$((fail+1)); echo "  FAIL $*"; }
want() { local m="$1"; shift; if "$@"; then ok "$m"; else bad "$m"; fi; }
for t in python3 wget; do command -v "$t" >/dev/null || { echo "  FAIL $t is needed"; exit 1; }; done
W="$(mktemp -d)"; STUB=""; RUN=""
trap 'kill $RUN $STUB 2>/dev/null; wait 2>/dev/null; rm -rf "$W"' EXIT

cat > "$W/stub.py" <<'PY'
import http.server, json, os, sys
w = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def out(self, code, body):
        self.send_response(code); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        if self.path.endswith("/versions"): return self.out(200, b"{}")
        name = "admin" if "federation-policy" in self.path else "approved"
        if os.path.exists(f"{w}/{name}.down"): return self.out(503, b"")
        if name == "approved" and self.headers.get("Authorization") != "Bearer tok.en": return self.out(401, b"")
        self.out(200, open(f"{w}/{name}.json", "rb").read())
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        if self.path == "/token":
            good = "client_id=app-instance-block" in body and "client_secret=probe-value" in body
            return self.out(200, b'{"access_token": "tok.en"}' if good else b'{"error":"invalid_client"}')
        open(f"{w}/report.json", "w").write(json.dumps(json.loads(body))); self.out(200, b"{}")
s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
open(f"{w}/port", "w").write(str(s.server_port)); s.serve_forever()
PY
python3 -I "$W/stub.py" "$W" & STUB=$!
for _ in $(seq 50); do [ -s "$W/port" ] && break; sleep 0.1; done
U="http://127.0.0.1:$(cat "$W/port")"

mkdir -p "$W/hug/bin"
cat > "$W/hug/bin/tuwunel" <<EOF
#!/bin/sh
cp "\$TUWUNEL_CONFIG" "$W/at-start"; env > "$W/tuwunel-env"
trap 'echo reload >> "$W/reloads"' USR1
trap 'echo stopped > "$W/stopped"; exit 7' TERM
while :; do sleep 0.1; done
EOF
chmod +x "$W/hug/bin/tuwunel"; : > "$W/reloads"
echo '[{"server": "Bad.Example"}, {"server":"spam.example"}]' > "$W/approved.json"
echo '[{"server":"evil.example"},{"server":"mesh.example"},{"server":"no\"t a, name"}]' > "$W/admin.json"
env MATRIX_BLOCKS_HOME="$W/hug" TUWUNEL_SERVER_NAME=mesh.example:8448 BLOCKS_INTERVAL=0.3 BLOCKS_SELF_URL="$U" \
  BLOCKS_ADMIN_URL="$U" BLOCKS_FEDERATION_URL="$U" BLOCKS_TOKEN_URL="$U/token" BLOCKS_CLIENT_ID=app-instance-block \
  BLOCKS_CLIENT_SECRET=probe-value sh "$HERE/matrix-blocks/run.sh" > "$W/log" 2>&1 & RUN=$!
C="$W/hug/state/blocks.toml"
until_() { for _ in $(seq 80); do eval "$1" 2>/dev/null && return 0; sleep 0.1; done; return 1; }

want "the first round writes a report" until_ '[ -s "$W/report.json" ]'
want "the config file exists, empty, before tuwunel starts" grep -qxF 'forbidden_remote_server_names = []' "$W/at-start"
want "both lists are blocked, exact names only" grep -qxF 'forbidden_remote_server_names = ["^bad[.]example$","^evil[.]example$","^spam[.]example$"]' "$C"
want "the file is valid TOML" python3 -I -c 'import sys,tomllib; tomllib.load(open(sys.argv[1],"rb"))' "$C"
want "admin-bff hears what is live and what was refused, and why" python3 -I - "$W/report.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1])); why = {x["server"]: x["reason"] for x in r["refused"]}
sys.exit(not (r["applied"] == ["evil.example"] and why.get("mesh.example") == "this mesh's own server"
              and len(why) == 2 and "not a server name" in why.values()))
PY
sleep 3; want "an unchanged list reloads tuwunel once, not every round" [ "$(wc -l < "$W/reloads")" = 1 ]
want "tuwunel never sees the machine sign-in's secret" sh -c "! grep -q probe-value '$W/tuwunel-env'"

touch "$W/admin.down" "$W/approved.down"; before="$(cat "$C")"; sleep 3
want "services that do not answer lift nothing" [ "$before" = "$(cat "$C")" ]
want "and are mentioned once each, not every round" [ "$(grep -c 'cannot read' "$W/log")" = 2 ]
rm "$W/admin.down" "$W/approved.down"; echo '{"error":"x"}' > "$W/approved.json"; sleep 2
want "an answer that is not a list lifts nothing" [ "$before" = "$(cat "$C")" ]
echo '[]' > "$W/approved.json"; echo '[]' > "$W/admin.json"
want "a removed block is lifted" until_ 'grep -qxF "forbidden_remote_server_names = []" "$C"'
echo '[{"server":"evil.example"}]' > "$W/admin.json"; until_ 'grep -q evil "$C"'
kill -TERM "$RUN"; wait "$RUN"; rc=$?; RUN=""
want "stopping the container stops tuwunel and passes its exit code on" [ "$rc$(cat "$W/stopped")" = 7stopped ]
want "the list outlives a restart" grep -q evil "$C"

want "no registration token: registration is off, not open" sh -c "grep -qx TUWUNEL_ALLOW_REGISTRATION=false '$W/tuwunel-env' && ! grep -q '^TUWUNEL_REGISTRATION_TOKEN' '$W/tuwunel-env'"

R="$HERE/compose.real.yaml"
want "compose starts tuwunel through run.sh" grep -qF 'entrypoint: ["/hug/busybox", "sh", "/matrix-blocks/run.sh"]' "$R"
want "compose, make and the key file use one name for the secret" sh -c "grep -qF '\${MATRIX_BLOCKS_CLIENT_SECRET:-}' '$R' && grep -q '^STACK_MEDIA_KEYS .*MATRIX_BLOCKS_CLIENT_SECRET' '$REPO/Makefile' && grep -q '^KEYS=.*MATRIX_BLOCKS_CLIENT_SECRET' '$HERE/gen-media-keys-env.sh'"
want "the seed creates the sign-in compose uses, with ROLE_SERVICE and no other way to sign in" sh -c "sed -n '/^ensure_matrix_blocks_client()/,/^}/p' '$HERE/seed-e2e.sh' | tr -d '\n' | grep 'id=app-instance-block.*grantTypes:\[\"client_credentials\"\].*Static Value.*ROLE_SERVICE' >/dev/null && grep -qF 'BLOCKS_CLIENT_ID: app-instance-block' '$R'"
want "the cluster's machine-only apps carry their role in the token, with one grant" python3 -I - "$REPO/specs/cluster/manifests/casdoor/init-job.yaml" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
only = set(re.findall(r'"([^"]+)"', re.search(r"MACHINE_ONLY = \{([^}]*)\}", s).group(1)))
narrow = set(re.findall(r'"([\w-]+)": "ROLE_(?:SERVICE|TEST_INGEST|MOD_DELEGATE)"', s)) | {"revocation"}
block = s[s.index("if name in MACHINE_ONLY:"):][:420]
sys.exit(not (narrow and only == narrow and '["client_credentials"]' in block and "Static Value" in block and '"value": role' in block))
PY
echo; echo "== matrix blocks: $pass passed, $fail failed =="; [ "$fail" -eq 0 ]
