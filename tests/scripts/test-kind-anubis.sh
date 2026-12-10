#!/usr/bin/env bash
# test-kind-anubis.sh — scripts/kind-anubis.sh puts the Anubis gate in front of the kind lane's domain door.
# Stubbed kubectl/docker/curl: no cluster, no network. Proves: it refuses without the look door; `up` applies Anubis
# with TARGET = the look door and sends EVERY labelled Ingress to anubis:8923; `down` sends them back; `status`
# fails (exit 2) when a browser request is NOT challenged and passes when it is.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "${HERE}/../.." && pwd)"
S="${REPO}/scripts/kind-anubis.sh"; P=0; F=0
ok()  { echo "  ok   $*"; P=$((P+1)); }
bad() { echo "  FAIL $*"; F=$((F+1)); }
W="$(mktemp -d)"; trap 'rm -rf "${W}"' EXIT; mkdir -p "${W}/bin"
cat > "${W}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "${STUB_LOG}"
a="$*"
case "$a" in
  *"get svc hugmesh-look-door"*) [ "${STUB_NODOOR:-0}" = 1 ] && exit 1; exit 0 ;;
  *"get ingress -l hugmesh.net/local-domains -o name"*) echo ingress.networking.k8s.io/door-a; echo ingress.networking.k8s.io/door-b ;;
  *"get ingress.networking.k8s.io/door-"*) echo '{"metadata":{"name":"x","managedFields":[1]},"spec":{"rules":[{"host":"a.test","http":{"paths":[{"path":"/","backend":{"service":{"name":"hugmesh-look-door","port":{"number":8080}}}}]}}]}}' ;;
  *"kustomize"*) echo 'env: [{name: TARGET, value: "http://hugmesh-fe-gateway.hugmesh-frontend.svc.cluster.local:8080"}]' ;;
  *"apply -f -"*) cat >> "${STUB_LOG}.applied" ;;
  *"get secret hugmesh-anubis-key"*) exit 0 ;;
  *"get deploy hugmesh-anubis -o jsonpath"*) echo "Anubis: 1/1 ready" ;;
  *"get deploy hugmesh-anubis"*) exit 0 ;;
  *"jsonpath={.items[0].spec.rules[0].host}"*) echo a.test ;;
  *"get ingress -l hugmesh.net/local-domains -o jsonpath"*) echo "door-a -> anubis" ;;
  *"get configmap -o name"*) echo configmap/hugmesh-anubis-policy-abc ;;
esac
exit 0
STUB
cat > "${W}/bin/docker" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat > "${W}/bin/curl" <<'STUB'
#!/usr/bin/env bash
case "$*" in *"-w"*) echo 200 ;; *) [ "${STUB_CHALLENGE:-1}" = 1 ] && echo "<title>Making sure you're not a bot!</title>" || echo "<title>mesh</title>" ;; esac
STUB
chmod +x "${W}/bin/"*
run() { STUB_LOG="${W}/log" PATH="${W}/bin:${PATH}" KUBECTL="${W}/bin/kubectl" bash "${S}" "$@"; }
: > "${W}/log"; : > "${W}/log.applied"

bash -n "${S}" && ok "the script parses" || bad "the script does not parse"
out="$(run 2>&1)"; rc=$?; [ "${rc}" = 2 ] && ok "no argument: usage, exit 2" || bad "no argument gave rc=${rc}"
out="$(STUB_NODOOR=1 run up 2>&1)"; rc=$?
{ [ "${rc}" != 0 ] && grep -q "make kind-domains" <<<"${out}"; } && ok "up refuses without the look door and names the fix" || bad "up without the door: rc=${rc}"
: > "${W}/log"; : > "${W}/log.applied"
out="$(run up 2>&1)"; rc=$?
[ "${rc}" = 0 ] && ok "up succeeds against the stubs" || bad "up rc=${rc}: ${out}"
grep -q "hugmesh-look-door.hugmesh-frontend.svc.cluster.local:8080" "${W}/log.applied" && ok "Anubis TARGET is the look door, not the gateway" || bad "TARGET not rewritten to the look door"
[ "$(grep -o '"name": "anubis"' "${W}/log.applied" | wc -l)" = 2 ] && ok "BOTH Ingresses are sent to anubis" || bad "not every Ingress was repointed"
grep -q '"number": 8923' "${W}/log.applied" && ok "the Ingress backend port is 8923" || bad "backend port is not 8923"
grep -q "set env deploy/hugmesh-anubis --from=secret/hugmesh-anubis-key" "${W}/log" && ok "the signing key comes from a Secret (no random key per start)" || bad "no persistent signing key"
grep -q "challenge: a browser request" <<<"${out}" && ok "up ends with a passing challenge check" || bad "no challenge confirmation"
out="$(STUB_CHALLENGE=0 run status 2>&1)"; rc=$?
{ [ "${rc}" = 2 ] && grep -q "NO CHALLENGE" <<<"${out}"; } && ok "status FAILS (exit 2) when a browser is not challenged" || bad "unchallenged door passed: rc=${rc}"
out="$(STUB_CHALLENGE=1 run status 2>&1)"; rc=$?
[ "${rc}" = 0 ] && ok "status passes when Anubis answers" || bad "challenged door failed: rc=${rc}"
: > "${W}/log.applied"; out="$(run down 2>&1)"
[ "$(grep -o '"name": "hugmesh-look-door"' "${W}/log.applied" | wc -l)" = 2 ] && ok "down sends BOTH Ingresses back to the look door" || bad "down did not restore the Ingresses"
grep -q "delete deploy/hugmesh-anubis" "${W}/log" && ok "down removes the gate" || bad "down left the gate"
echo "test-kind-anubis: ${P} passed, ${F} failed"
[ "${F}" -eq 0 ]
