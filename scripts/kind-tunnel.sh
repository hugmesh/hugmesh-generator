#!/usr/bin/env bash
# kind-tunnel.sh — publish the kind lane's front door through a Cloudflare tunnel (the
# go-live "cloudflare-tunnel" door, on the kind lane).
#
# WHAT IT DOES. The kind node publishes ingress-nginx-internal's :443 on the host as
# 127.0.0.1:8443 (specs/cluster/bootstrap/kind-local/kind-local.yaml extraPortMappings). This
# script runs a PINNED `cloudflared` container on the HOST network (so it can dial that
# loopback port), reading the tunnel token from a FILE, and the tunnel's public hostname
# routes to it. The route itself is remote state: a token-run tunnel takes its ingress from
# the Cloudflare dashboard (Zero Trust -> Networks -> Tunnels -> Public hostname), NOT from
# any file here. Set, per hostname:
#
#     Service  https://127.0.0.1:8443      (this is the kind node's TLS door)
#     TLS      "No TLS Verify" ON          (ingress-nginx serves its default, self-signed cert)
#
# The Host header passes through unchanged, which is what the kind ingress routes on: a
# domain needs an Ingress rule (`make kind-domains` adds one per recorded domain) or
# ingress-nginx answers 404 from its default server.
#
#   scripts/kind-tunnel.sh up [--dry-run]   start (idempotent: a running tunnel is reused)
#   scripts/kind-tunnel.sh down             stop and remove the container (the token file is KEPT)
#   scripts/kind-tunnel.sh status           alive AND connected to the edge? (non-zero when not)
#
# REFUSALS (fail closed; each names its fix):
#   * KIND_TUNNEL_ACCESS_CONFIRMED=1 not set. A public hostname in front of a lane that seeds
#     deterministic test identities must sit behind an access policy (Cloudflare Access).
#     This script cannot see that policy, so the operator states it; nothing is assumed.
#   * KIND_TUNNEL_DOMAINS empty. The domains to publish, space or comma separated: each is
#     probed THROUGH the local door (Host header) and must answer 200 on /login/ before
#     the tunnel starts, so a tunnel is never started in front of a 404.
#   * the token file is missing, empty, a directory, or readable by group/other.
#   * the local door does not answer at all (no cluster).
#
# SECRETS. The token is read by cloudflared from a read-only bind mount (--token-file); it is
# never put in argv, the environment, a log line or this script's output. Only the file's
# existence, size and mode are inspected. State lives in the gitignored tests/stack/.run/.
#
# Environment: KIND_TUNNEL_DOMAINS, KIND_TUNNEL_ACCESS_CONFIRMED, KIND_TUNNEL_TOKEN_FILE
# (default <state>/tunnel-token), KIND_TUNNEL_NAME (container, default hugmesh-kind-cloudflared),
# KIND_TUNNEL_IMAGE (default: a digest pin of cloudflared 2026.11.2, which has --token-file), KIND_TUNNEL_METRICS_PORT
# (default 20242, loopback only: `status` reads /ready there), KIND_HTTPS_PORT (default 8443),
# KIND_TUNNEL_PROTOCOL (default http2; quic or auto to override),
# KIND_CONTEXT is not needed (this never calls kubectl).
# Offline guard: tests/scripts/test-kind-tunnel.sh.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "${HERE}/.." && pwd)"
STATE="${KIND_TUNNEL_STATE_DIR:-${REPO}/tests/stack/.run/kind-tunnel}"
NAME="${KIND_TUNNEL_NAME:-hugmesh-kind-cloudflared}"
# Pinned by digest (cloudflared 2026.11.2). The pin must support `tunnel run --token-file` (added after
# 2024.10.0, which rejects the flag and prints its usage text): a tag older than that fails at start.
IMAGE="${KIND_TUNNEL_IMAGE:-cloudflare/cloudflared@sha256:55c7e3e8d89d5e8d20b75a82f3602cbf98e06db406e73e282073cfdc5a9a3af6}"
SPORT="${KIND_HTTPS_PORT:-8443}"
MPORT="${KIND_TUNNEL_METRICS_PORT:-20242}"
TOKEN_FILE="${KIND_TUNNEL_TOKEN_FILE:-${STATE}/tunnel-token}"
# http2 = TCP to the edge. cloudflared's default (quic = UDP 7844) times out behind a VPN / kill-switch
# that drops UDP ("failed to dial to edge with quic: timeout"); TCP works everywhere. quic|auto to override.
PROTO="${KIND_TUNNEL_PROTOCOL:-http2}"

die()  { echo "kind-tunnel: $*" >&2; exit 1; }
log()  { echo "==> $*"; }
usage() { echo "usage: $0 up [--dry-run] | down | status" >&2; exit 2; }

domains() { printf '%s\n' "${KIND_TUNNEL_DOMAINS:-}" | tr ', ' '\n\n' | sed '/^$/d'; }
valid_domain() { grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$' <<<"$1"; }

running() { [ "$(docker inspect -f '{{.State.Running}}' "${NAME}" 2>/dev/null)" = true ]; }

# The argv that is run, spelled once (also what --dry-run prints). No secret in it.
run_argv() {
  # --user: the token file is mode 600 and owned by the invoking user, and the image's own non-root
  # user could not read it ("Failed to read token file: permission denied").
  printf '%s\n' docker run -d --name "${NAME}" --network host --restart no --user "$(id -u):$(id -g)" \
    -v "${TOKEN_FILE}:/run/tunnel-token:ro" "${IMAGE}" \
    tunnel --no-autoupdate --protocol "${PROTO}" --metrics "127.0.0.1:${MPORT}" run --token-file /run/tunnel-token
}

check_token() {
  [ -e "${TOKEN_FILE}" ] || die "no tunnel token file at ${TOKEN_FILE}. Save the token there (mode 600), or set KIND_TUNNEL_TOKEN_FILE. This script never creates or fetches one."
  [ -f "${TOKEN_FILE}" ] || die "${TOKEN_FILE} is not a regular file"
  [ -s "${TOKEN_FILE}" ] || die "${TOKEN_FILE} is empty"
  local mode; mode="$(stat -c '%a' "${TOKEN_FILE}" 2>/dev/null)" || die "cannot stat ${TOKEN_FILE}"
  case "${mode}" in
    400|600) ;;
    *) die "${TOKEN_FILE} is mode ${mode}: a tunnel token must not be readable by group or other (chmod 600)" ;;
  esac
}

# Probe a domain THROUGH the local kind door by Host header: --resolve pins the name to loopback.
door_code() { curl -sk -o /dev/null -m 10 -w '%{http_code}' --resolve "$1:${SPORT}:127.0.0.1" "https://$1:${SPORT}/login/" 2>/dev/null; }

check_door() {
  local d code any=""
  while read -r d; do
    [ -n "${d}" ] || continue
    any=1
    valid_domain "${d}" || die "'${d}' is not a plain lower-case DNS name"
    code="$(door_code "${d}")"
    case "${code}" in
      200) log "local door answers 200 for ${d}" ;;
      000) die "the kind door on 127.0.0.1:${SPORT} did not answer for ${d}: is the cluster up (make kind-up)? Refusing to start a tunnel in front of nothing." ;;
      *)   die "the kind door answers ${code} for ${d}, not 200 on /login/. Record the domain and run 'make kind-domains' first; a tunnel in front of a ${code} is a public error page." ;;
    esac
  done < <(domains)
  [ -n "${any}" ] || die "KIND_TUNNEL_DOMAINS is empty: name the domain(s) to publish, e.g. KIND_TUNNEL_DOMAINS=example.org"
}

cmd_up() {
  local dry="${1:-}"
  [ "${KIND_TUNNEL_ACCESS_CONFIRMED:-}" = 1 ] || die "refusing to publish the kind lane: set KIND_TUNNEL_ACCESS_CONFIRMED=1 to state that an access policy (Cloudflare Access) gates the hostname. The kind lane seeds deterministic test identities; an ungated public door exposes them."
  command -v docker >/dev/null 2>&1 || die "docker is not installed"
  command -v curl >/dev/null 2>&1 || die "curl is not installed"
  check_token
  check_door
  if [ -n "${dry}" ]; then
    log "dry run: would run (the token is read from ${TOKEN_FILE} by cloudflared, never printed):"
    run_argv | paste -sd' ' -
    return 0
  fi
  if running; then log "tunnel container ${NAME} is already running (reused)"; return 0; fi
  docker rm -f "${NAME}" >/dev/null 2>&1 || true
  mkdir -p "${STATE}" && chmod 700 "${STATE}"
  mapfile -t argv < <(run_argv)
  "${argv[@]}" >/dev/null || die "docker run failed"
  log "waiting for the tunnel to connect to the edge"
  local i
  for i in $(seq 1 30); do
    if cmd_status >/dev/null 2>&1; then
      log "tunnel UP: connected to the Cloudflare edge. Public hostname origin must be https://127.0.0.1:${SPORT} (No TLS Verify)."
      return 0
    fi
    running || break
    sleep 2
  done
  echo "kind-tunnel: the tunnel did not connect. Last log lines (cloudflared logs carry no token):" >&2
  docker logs --tail 15 "${NAME}" 2>&1 | sed 's/^/    /' >&2
  die "tunnel is not connected (a stale or wrong token logs 'Invalid tunnel secret'). It was left running for inspection; 'down' removes it."
}

cmd_down() {
  if docker inspect "${NAME}" >/dev/null 2>&1; then
    docker rm -f "${NAME}" >/dev/null && log "tunnel container ${NAME} removed (token file kept)"
  else
    log "no tunnel container ${NAME}"
  fi
}

# Alive is not connected: the container can run while the edge rejects it. /ready answers 200
# only with at least one registered connection.
cmd_status() {
  running || { echo "tunnel: container ${NAME} is not running"; return 1; }
  local body code
  body="$(curl -s -m 5 -w '\n%{http_code}' "http://127.0.0.1:${MPORT}/ready" 2>/dev/null)" || { echo "tunnel: running but /ready on 127.0.0.1:${MPORT} did not answer"; return 1; }
  code="$(printf '%s' "${body}" | tail -1)"
  if [ "${code}" = 200 ]; then
    echo "tunnel: running and connected ($(printf '%s' "${body}" | head -1))"
  else
    echo "tunnel: running but NOT connected to the edge (ready=${code})"; return 1
  fi
}

sub="${1:-}"; [ $# -gt 0 ] && shift
case "${sub}" in
  up)
    case "${1:-}" in --dry-run) cmd_up 1 ;; "") cmd_up "" ;; *) usage ;; esac ;;
  down)   cmd_down ;;
  status) cmd_status ;;
  *) usage ;;
esac
