#!/usr/bin/env bash
# test-anubis-front.sh: `make stack-up ANUBIS=1` puts the HTTPS front door behind the Anubis gate.
#
# Before this, ANUBIS=1 gated only :8923 and the onion's :80. The HTTPS door (the origin a tunnel
# or TLS proxy points at) went straight to the fe-gateway, so a "gated" stack was open on its
# public door. Proved WITHOUT a running stack:
#   1) the Makefile adds compose.anubis-front.yaml only while ANUBIS is set (a plain stack stays
#      byte-identical) and keeps the old `--profile anubis` gating spelling;
#   2) the overlay routes the front through anubis-gate.sh, depends on hugmesh-anubis, and turns
#      USE_REMOTE_ADDRESS off (nginx supplies X-Real-IP);
#   3) anubis-gate.sh turns the REAL default.conf into a gated one: upstream hugmesh-anubis:8923
#      (no ungated proxy_pass left in the platform server), X-Real-IP from CF-Connecting-IP with a
#      socket fallback, the headscale block untouched;
#   4) it fails closed: a default.conf that lost a line it rewrites makes it exit 1 and write nothing;
#   5) nginx accepts the generated config (docker + openssl; skipped if either is absent).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; REPO="$(cd "${HERE}/../.." && pwd)"
CONF="${HERE}/tls-front/default.conf"; GATE="${HERE}/tls-front/anubis-gate.sh"
OVERLAY="${HERE}/compose.anubis-front.yaml"; MK="${REPO}/Makefile"
pass=0; fail=0; ok() { pass=$((pass+1)); echo "  ok   $1"; }; bad() { fail=$((fail+1)); echo "  FAIL $1"; }
T="$(mktemp -d "${TMPDIR:-/tmp}/anubis-front.XXXXXX")"; trap 'rm -rf "${T}"' EXIT

# 1) Makefile wiring
grep -qE '^STACK_ANUBIS_FRONT_FLAGS := \$\(if \$\(strip \$\(ANUBIS\)\),-f \$\(STACK_ANUBIS_FRONT_COMPOSE\),\)' "${MK}" \
  && ok "overlay flag is gated on \$(ANUBIS)" || bad "STACK_ANUBIS_FRONT_FLAGS is not gated on \$(ANUBIS)"
grep -qF 'STACK_ANUBIS_FRONT_COMPOSE := tests/stack/compose.anubis-front.yaml' "${MK}" \
  && ok "overlay path is the committed file" || bad "STACK_ANUBIS_FRONT_COMPOSE does not name compose.anubis-front.yaml"
grep -E '^STACK_EGRESS_FLAGS :=' "${MK}" | grep -F '$(if $(strip $(ANUBIS)),--profile anubis,) $(STACK_ANUBIS_FRONT_FLAGS)' >/dev/null \
  && ok "STACK_EGRESS_FLAGS carries the overlay right after the anubis profile" || bad "STACK_EGRESS_FLAGS does not carry STACK_ANUBIS_FRONT_FLAGS"

# 2) overlay
grep -qF 'anubis-gate.sh' "${OVERLAY}" && ok "overlay starts the front through anubis-gate.sh" || bad "overlay does not use anubis-gate.sh"
grep -qE 'hugmesh-anubis: *\{ *condition: *service_started' "${OVERLAY}" && ok "front waits for hugmesh-anubis" || bad "front does not depend on hugmesh-anubis"
grep -qE 'USE_REMOTE_ADDRESS: *"false"' "${OVERLAY}" && ok "Anubis reads the client address from X-Real-IP" || bad "USE_REMOTE_ADDRESS is not false"
grep -qE '^    volumes: !override' "${OVERLAY}" && ok "front volumes REPLACE the base list (!override), so the base default.conf mount cannot survive" || bad "front volumes are merged, not overridden: the base ./tls-front/default.conf bind stays and the gate never takes effect"
grep -qE '^\s+- \./tls-front:/etc/hugmesh-front:ro' "${OVERLAY}" && ok "source conf mounted read-only" || bad "tls-front is not mounted at /etc/hugmesh-front:ro"

# 3) the generated config
ANUBIS_GATE_SRC="${CONF}" ANUBIS_GATE_OUT="${T}/gated.conf" ANUBIS_GATE_NO_EXEC=1 sh "${GATE}" && ok "gate script runs against the real default.conf" || bad "gate script failed on the real default.conf"
G="${T}/gated.conf"
grep -qF 'set $fe_gateway hugmesh-anubis;' "${G}" && ok "upstream name is hugmesh-anubis" || bad "upstream name is not hugmesh-anubis"
[ "$(grep -cF 'proxy_pass http://$fe_gateway:8923$request_uri;' "${G}")" = 2 ] && ok "both platform proxy_pass lines go to :8923" || bad "expected exactly 2 proxy_pass lines to :8923"
grep -qF 'hugmesh-fe-gateway' "${G}" && grep -F 'hugmesh-fe-gateway' "${G}" | grep -v '^\s*#' >/dev/null && bad "an uncommented hugmesh-fe-gateway upstream is still in the gated conf" || ok "no ungated fe-gateway upstream remains"
grep -qF ':8080$request_uri;' <(awk '/server_name localhost;/{f=1} /server_name ~\^hs\\\./{f=0} f' "${G}") && bad "the platform server still has a :8080 proxy_pass" || ok "the platform server has no :8080 proxy_pass"
grep -qE '^map \$http_cf_connecting_ip \$anubis_client_ip' "${G}" && ok "client address map is present" || bad "client address map is missing"
[ "$(grep -cF 'proxy_set_header X-Real-IP $anubis_client_ip;' "${G}")" = 2 ] && ok "platform and assistant servers send the visitor address" || bad "X-Real-IP rewrite did not apply exactly once"
[ "$(grep -cF 'proxy_set_header X-Real-IP $remote_addr;' "${G}")" = 1 ] && ok "headscale block keeps the socket address" || bad "headscale block was rewritten"
grep -qF 'proxy_pass http://$headscale:8080$request_uri;' "${G}" && ok "headscale still proxies straight to headscale (not gated)" || bad "headscale upstream changed"

# 3b) the assistant block goes through ITS gate, the headscale block stays direct
grep -qF 'set $assistant hugmesh-anubis-assistant;' "${G}" && grep -qF 'proxy_pass http://$assistant:8923$request_uri;' "${G}" \
  && ok "assistant host goes through hugmesh-anubis-assistant:8923" || bad "assistant host is not gated"
! grep -qF 'hugmesh-open-webui' "${G}" && ok "no path reaches hugmesh-open-webui ungated" || bad "generated config still names hugmesh-open-webui"
grep -qF 'set $headscale hugmesh-headscale;' "${G}" && ok "headscale block untouched" || bad "headscale block changed"
awk '/^server *\{/{b++} b==2 && /X-Real-IP \$anubis_client_ip/{f=1} END{exit f}' "${G}" && ok "headscale keeps the socket address" || bad "headscale block was rewritten"
grep -qF 'hugmesh-anubis-assistant:' "${OVERLAY}" && ok "overlay defines the assistant gate" || bad "overlay lacks hugmesh-anubis-assistant"
# 4) fails closed
sed 's|set \$fe_gateway hugmesh-fe-gateway;|set $fe_gateway renamed;|' "${CONF}" > "${T}/drift.conf"
ANUBIS_GATE_SRC="${T}/drift.conf" ANUBIS_GATE_OUT="${T}/drift.out" ANUBIS_GATE_NO_EXEC=1 sh "${GATE}" >/dev/null 2>&1; rc=$?
{ [ "${rc}" = 1 ] && [ ! -e "${T}/drift.out" ]; } && ok "a default.conf that drifted makes the gate refuse (rc 1, nothing written)" || bad "a drifted default.conf was not refused (rc ${rc})"

# 5) nginx accepts it
if command -v docker >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1 && docker image inspect nginx:1.27-alpine >/dev/null 2>&1; then
  mkdir -p "${T}/tls"; openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost -keyout "${T}/tls/server.key" -out "${T}/tls/fullchain.crt" >/dev/null 2>&1
  if docker run --rm -v "${HERE}/tls-front:/etc/hugmesh-front:ro" -v "${T}/tls:/etc/hugmesh-tls:ro" -e ANUBIS_GATE_NO_EXEC=1 \
       --add-host hugmesh-anubis:127.0.0.1 --add-host hugmesh-fe-gateway:127.0.0.1 --add-host hugmesh-headscale:127.0.0.1 --add-host hugmesh-anubis-assistant:127.0.0.1 --add-host hugmesh-open-webui:127.0.0.1 \
       --entrypoint /bin/sh nginx:1.27-alpine -c 'sh /etc/hugmesh-front/anubis-gate.sh && nginx -t' >"${T}/nginx.log" 2>&1; then
    ok "nginx -t accepts the generated config (busybox sed/awk in the real image)"
  else bad "nginx -t rejected the generated config: $(tail -3 "${T}/nginx.log" | tr '\n' ' ')"; fi
else echo "  skip nginx -t (needs docker, openssl and the nginx:1.27-alpine image)"; fi

echo "== ${pass} passed, ${fail} failed =="; [ "${fail}" = 0 ]
