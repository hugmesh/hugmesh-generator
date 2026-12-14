#!/usr/bin/env bash
# test-kind-tunnel.sh — offline guard for the kind lane's Cloudflare tunnel door
# (scripts/kind-tunnel.sh, `make kind-tunnel`).
#
# No cluster, no network, no real docker. docker and curl are STUBS that record every call, so the
# assertions are on what the script actually ran, never on a grep of its source. Pins:
#   A. it parses;
#   B. FAIL CLOSED, each with its fix named and NOTHING started: no access confirmation, no domain,
#      a bad domain name, a missing / empty / group-readable token, a local door that answers 404 or
#      not at all;
#   C. THE ARGV (image pinned by DIGEST: 2024.10.0 has no --token-file and dies printing usage, which
#      stubs cannot see; the live proof is `make kind-tunnel`): host network, a read-only bind of the token FILE, --token-file, a loopback-only
#      metrics port, a pinned image tag, no auto-restart; and the token's CONTENT appears nowhere in
#      the argv, the output or the stub's call log;
#   D. `up` against stubs starts exactly one container and declares UP only when /ready says so;
#      a tunnel that never becomes ready dies naming the log; a re-run reuses a running tunnel;
#   E. `status` says "not connected" for a running container whose /ready is not 200;
#   F. `down` removes the container and KEEPS the token file;
#   G. the state dir is gitignored (the token file may live there).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
SCRIPT="${REPO}/scripts/kind-tunnel.sh"
W="$(mktemp -d "${TMPDIR:-/tmp}/kind-tunnel-test.XXXXXX")"
trap 'rm -rf "${W}"' EXIT
pass=0; fail=0
ok()  { echo "  PASS $*"; pass=$((pass+1)); }
bad() { echo "  FAIL $*"; fail=$((fail+1)); }
expect() { # expect "label" want_rc  cmd...
  local label="$1" want="$2"; shift 2
  local out rc; out="$("$@" 2>&1)"; rc=$?
  LAST_OUT="${out}"
  if [ "${rc}" -eq "${want}" ]; then ok "${label}"; else bad "${label} (rc ${rc}, wanted ${want}): ${out}"; fi
}
has() { grep -Fq -- "$1" <<<"${LAST_OUT}"; }

bash -n "${SCRIPT}" && ok "A. parses" || bad "A. does not parse"

BIN="${W}/bin"; mkdir -p "${BIN}"; CALLS="${W}/calls"; : > "${CALLS}"
SECRET="s3cr3t-token-value-DO-NOT-LEAK"
TOK="${W}/token"; printf '%s\n' "${SECRET}" > "${TOK}"; chmod 600 "${TOK}"
# docker stub: records argv; `inspect` reports Running per $W/running; `run` marks it running.
cat > "${BIN}/docker" <<STUB
#!/usr/bin/env bash
echo "docker \$*" >> "${CALLS}"
case "\$1" in
  inspect) if [ -e "${W}/running" ]; then echo true; exit 0; fi; exit 1 ;;
  run) [ -e "${W}/runfail" ] && exit 1; touch "${W}/running"; echo deadbeef ;;
  rm) rm -f "${W}/running" ;;
  logs) echo "ERR Invalid tunnel secret" ;;
esac
exit 0
STUB
# curl stub: the local door answers per \$W/door (default 200); /ready per \$W/ready (default 200).
cat > "${BIN}/curl" <<STUB
#!/usr/bin/env bash
echo "curl \$*" >> "${CALLS}"
args="\$*"
case "\$args" in
  *"/ready"*) c=\$(cat "${W}/ready" 2>/dev/null || echo 200); printf '{"status":200,"readyConnections":1}\n%s' "\$c" ;;
  *) c=\$(cat "${W}/door" 2>/dev/null || echo 200); printf '%s' "\$c" ;;
esac
STUB
chmod +x "${BIN}/docker" "${BIN}/curl"
run() { env PATH="${BIN}:${PATH}" KIND_TUNNEL_STATE_DIR="${W}/state" KIND_TUNNEL_TOKEN_FILE="${TOK}" \
  KIND_TUNNEL_NAME=t-tunnel "$@"; }
OKENV=(KIND_TUNNEL_ACCESS_CONFIRMED=1 KIND_TUNNEL_DOMAINS=mesh.example.org)
started() { grep -q '^docker run' "${CALLS}"; }

: > "${CALLS}"
expect "B. refuses without the access confirmation" 1 run KIND_TUNNEL_DOMAINS=mesh.example.org bash "${SCRIPT}" up
has "KIND_TUNNEL_ACCESS_CONFIRMED=1" && ok "B. ...and names the fix" || bad "B. no fix named"
expect "B. refuses with no domain" 1 run KIND_TUNNEL_ACCESS_CONFIRMED=1 bash "${SCRIPT}" up
expect "B. refuses a bad domain name" 1 run KIND_TUNNEL_ACCESS_CONFIRMED=1 KIND_TUNNEL_DOMAINS='Bad_Name' bash "${SCRIPT}" up
expect "B. refuses a missing token file" 1 run "${OKENV[@]}" KIND_TUNNEL_TOKEN_FILE="${W}/nope" bash "${SCRIPT}" up
: > "${W}/empty"; chmod 600 "${W}/empty"
expect "B. refuses an empty token file" 1 run "${OKENV[@]}" KIND_TUNNEL_TOKEN_FILE="${W}/empty" bash "${SCRIPT}" up
cp "${TOK}" "${W}/loose"; chmod 644 "${W}/loose"
expect "B. refuses a group/other-readable token" 1 run "${OKENV[@]}" KIND_TUNNEL_TOKEN_FILE="${W}/loose" bash "${SCRIPT}" up
echo 404 > "${W}/door"
expect "B. refuses a domain the local door answers 404 for" 1 run "${OKENV[@]}" bash "${SCRIPT}" up
has "kind-domains" && ok "B. ...and names make kind-domains" || bad "B. no kind-domains hint"
echo 000 > "${W}/door"
expect "B. refuses when the local door does not answer" 1 run "${OKENV[@]}" bash "${SCRIPT}" up
has "make kind-up" && ok "B. ...and names make kind-up" || bad "B. no kind-up hint"
started && bad "B. a refusal started a container" || ok "B. no refusal started anything"
rm -f "${W}/door"

: > "${CALLS}"
expect "C. --dry-run succeeds" 0 run "${OKENV[@]}" bash "${SCRIPT}" up --dry-run
for want in "--network host" "-v ${TOK}:/run/tunnel-token:ro" "--token-file /run/tunnel-token" \
            "--metrics 127.0.0.1:20242" "--restart no" "--protocol http2" "--user $(id -u):$(id -g)" "cloudflare/cloudflared@sha256:"; do
  has "${want}" && ok "C. argv has: ${want}" || bad "C. argv lacks: ${want}"
done
grep -Fq "${SECRET}" <<<"${LAST_OUT}" && bad "C. the token leaked into the output" || ok "C. the token is not in the output"
started && bad "C. --dry-run started a container" || ok "C. --dry-run started nothing"

: > "${CALLS}"; rm -f "${W}/running"
expect "D. up starts and reports UP when /ready is 200" 0 run "${OKENV[@]}" bash "${SCRIPT}" up
[ "$(grep -c '^docker run' "${CALLS}")" = 1 ] && ok "D. exactly one container started" || bad "D. not exactly one docker run"
grep -Fq "${SECRET}" "${CALLS}" && bad "D. the token reached a command line" || ok "D. the token is in no command line"
expect "D. a re-run reuses the running tunnel" 0 run "${OKENV[@]}" bash "${SCRIPT}" up
[ "$(grep -c '^docker run' "${CALLS}")" = 1 ] && ok "D. ...without a second docker run" || bad "D. a re-run started another"
echo 503 > "${W}/ready"
expect "E. status: running but not connected is a failure" 1 run bash "${SCRIPT}" status
has "NOT connected" && ok "E. ...and says so" || bad "E. does not say not connected"
rm -f "${W}/ready"
expect "E. status: running and connected is ok" 0 run bash "${SCRIPT}" status

expect "F. down succeeds" 0 run bash "${SCRIPT}" down
[ -e "${W}/running" ] && bad "F. the container is still there" || ok "F. the container was removed"
[ -s "${TOK}" ] && ok "F. the token file is kept" || bad "F. the token file was deleted"

: > "${CALLS}"; rm -f "${W}/running"; echo 503 > "${W}/ready"
expect "D. a tunnel that never connects fails and names the log" 1 run "${OKENV[@]}" bash -c "sleep() { :; }; export -f sleep; bash '${SCRIPT}' up"
has "Invalid tunnel secret" && ok "D. ...showing the log tail" || bad "D. no log tail shown"
rm -f "${W}/ready"

# H. THE DOCKER STACK LANE (TUNNEL_LANE=stack): its own names, container, port and state; refuses a
#    Casdoor that still takes the factory admin; records what went live and forgets it on down.
: > "${CALLS}"; rm -f "${W}/running" "${W}/ready"
PRE="${W}/preflight"; printf '#!/usr/bin/env bash\necho "preflight bind=${STACK_BIND_ADDR}" >> "%s"\n[ -e "%s" ] && exit 1\nexit 0\n' "${CALLS}" "${W}/factory" > "${PRE}"
srun() { env PATH="${BIN}:${PATH}" TUNNEL_LANE=stack STACK_TUNNEL_STATE_DIR="${W}/sstate" \
  STACK_TUNNEL_TOKEN_FILE="${TOK}" STACK_TUNNEL_ADMIN_PREFLIGHT="${PRE}" "$@"; }
SOK=(STACK_TUNNEL_ACCESS_CONFIRMED=1 STACK_TUNNEL_DOMAINS=mesh.example.org,www.mesh.example.org)
expect "H. stack: refuses without its own access statement" 1 srun STACK_TUNNEL_DOMAINS=mesh.example.org KIND_TUNNEL_ACCESS_CONFIRMED=1 bash "${SCRIPT}" up
has "STACK_TUNNEL_ACCESS_CONFIRMED=1" && ok "H. ...naming the STACK_ variable" || bad "H. names the wrong variable"
echo 000 > "${W}/door"
expect "H. stack: refuses when the front door does not answer" 1 srun "${SOK[@]}" bash "${SCRIPT}" up
has "make stack-up" && ok "H. ...and names make stack-up" || bad "H. no stack-up hint"
rm -f "${W}/door"; touch "${W}/factory"
expect "H. stack: refuses while a Casdoor takes the factory admin" 1 srun "${SOK[@]}" bash "${SCRIPT}" up
has "make stack-seed" && ok "H. ...and names make stack-seed" || bad "H. no stack-seed hint"
grep -q "preflight bind=0.0.0.0" "${CALLS}" && ok "H. the preflight ran as a public bind" || bad "H. the preflight did not run forced"
started && bad "H. a stack refusal started a container" || ok "H. no stack refusal started anything"
rm -f "${W}/factory"; : > "${CALLS}"
expect "H. stack: --dry-run" 0 srun "${SOK[@]}" PUBLIC_HTTPS_PORT=8499 bash "${SCRIPT}" up --dry-run
for want in "--name hugmesh-stack-cloudflared" "--metrics 127.0.0.1:20243" "mesh.example.org:8499:127.0.0.1"; do
  { has "${want}" || grep -Fq -- "${want}" "${CALLS}"; } && ok "H. stack argv/probe has: ${want}" || bad "H. stack lacks: ${want}"
done
: > "${CALLS}"
expect "H. stack: up" 0 srun "${SOK[@]}" bash "${SCRIPT}" up
[ "$(cat "${W}/sstate/domains" 2>/dev/null | paste -sd' ')" = "mesh.example.org www.mesh.example.org" ] \
  && ok "H. up records the published domains" || bad "H. domains not recorded"
expect "H. stack: status names the domains" 0 srun bash "${SCRIPT}" status
has "domains: mesh.example.org www.mesh.example.org" && ok "H. ...yes" || bad "H. status has no domains line"
expect "H. stack: down" 0 srun bash "${SCRIPT}" down
[ -e "${W}/sstate/domains" ] && bad "H. down kept the domains record" || ok "H. down forgets what went live"
[ -s "${TOK}" ] && ok "H. ...and keeps the token" || bad "H. the token was deleted"
(cd "${REPO}" && git check-ignore -q tests/stack/.run/stack-tunnel/tunnel-token) && ok "H. the stack state dir is gitignored" || bad "H. the stack state dir is NOT gitignored"
expect "H. an unknown lane is refused" 2 env TUNNEL_LANE=other bash "${SCRIPT}" status

(cd "${REPO}" && git check-ignore -q tests/stack/.run/kind-tunnel/tunnel-token) && ok "G. the state dir is gitignored" || bad "G. the state dir is NOT gitignored"

echo "test-kind-tunnel: ${pass} passed, ${fail} failed"
[ "${fail}" -eq 0 ]
