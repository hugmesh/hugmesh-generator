#!/usr/bin/env bash
# kind-load-images.sh — build the first-party images the KIND_PROFILE=sso slice
# runs and load them into the kind node under the EXACT refs the rendered
# manifests pull. The cluster manifests rewrite every first-party image to
# registry.hugmesh.net/hugmesh/<repo>:main (kustomize `images:` blocks; the
# gateway chart too) and reference the in-cluster Harbor — which is empty
# on a fresh kind cluster, so ArgoCD would sit in ImagePullBackOff forever.
# `kind load` places each image directly into the node's containerd store where
# IfNotPresent finds it and no pull (or harbor-registry pull Secret) happens.
#
# Sources come from the SAME ./.stack-src tree the compose stack builds from
# (scripts/clone-all-repos.sh — idempotent clone/update to origin/main), so a
# kind run proves the same code the compose proof runs. `make kind-images`
# drives clone + this script.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
STACK_SRC="${STACK_SRC:-${REPO_ROOT}/.stack-src}"
CLUSTER_NAME="${KIND_CLUSTER_NAME:-hugmesh-local}"
REGISTRY="registry.hugmesh.net/hugmesh"

# shellcheck source=scripts/_tools-path-lib.sh
. "${SCRIPT_DIR}/_tools-path-lib.sh"; hugmesh_tools_path
for bin in docker kind; do
  command -v "${bin}" >/dev/null 2>&1 || { echo "missing required tool: ${bin}" >&2; exit 1; }
done
[ -d "${STACK_SRC}" ] || { echo "STACK_SRC ${STACK_SRC} missing — run 'make stack-clone' first" >&2; exit 1; }

# The Java images (gateway, user-bff, admin-bff, federation-api) resolve org-private
# net.hugmesh artifacts through
# their committed settings.xml (${env.CI_API_V4_URL} group registry) — locally
# that is the m2-bootstrap static-registry container (tests/stack/
# m2-bootstrap.sh writes its bridge address into .m2-registry.env, the same
# file `make stack-build` threads into docker compose). BuildKit is required
# for their optional RUN --mount=type=secret.
export DOCKER_BUILDKIT=1

# BUILD_NETWORK=host — build with the HOST network stack instead of docker's bridge.
#
# WHY: docker's default bridge is MTU 1500. If the host's default route is a tunnel
# with a smaller MTU — WireGuard is 1420, tailscale 1280 — every build pushes
# 1500-byte frames into it and the oversized ones are black-holed. DNS and small
# GETs still succeed, so the network looks healthy; only large TLS payloads hang,
# and `npm install` dies after ~80s with
#     npm error code ETIMEDOUT
#     npm error network request to https://registry.npmjs.org/... failed
#
# Measured on this host 2026-08-21 (default route wg-IS-US-1, mtu 1420, vs docker0
# mtu 1500):  default bridge 79.5s and FAILING  |  host network 0.42s.
#
# TWO TRAPS worth recording, because both look like the answer and are not:
#  * The DNS answer for registry.npmjs.org is AAAA-only and containers cannot route
#    v6, which makes IPv6 look like the culprit. It is not — forcing
#    NODE_OPTIONS=--dns-result-order=ipv4first still took 79.5s. It is framing, not
#    resolution.
#  * A custom `docker network create --opt com.docker.network.driver.mtu=1420` DOES
#    fix it for `docker run`, but BUILDKIT REJECTS a custom network name:
#      network mode "<name>" not supported by buildkit
#    Only host/none/default are accepted, so `host` is the usable knob here.
#
# Unset, nothing changes and the bridge is used exactly as before.
BUILD_NET_ARGS=()
if [ -n "${BUILD_NETWORK:-}" ]; then
  case "${BUILD_NETWORK}" in
    host|none|default) ;;
    *)
      echo "BUILD_NETWORK='${BUILD_NETWORK}': buildkit accepts only host, none or default." >&2
      echo "  A custom docker network fixes the MTU for 'docker run' but NOT for builds." >&2
      echo "  Use BUILD_NETWORK=host (see the comment above this check)." >&2
      exit 2 ;;
  esac
  BUILD_NET_ARGS=(--network "${BUILD_NETWORK}")
  echo "==> BUILD_NETWORK=${BUILD_NETWORK} (bypasses the docker bridge MTU)"
fi
M2_ENV="${REPO_ROOT}/tests/stack/.m2-registry.env"
M2_ARGS=()
if [ -f "${M2_ENV}" ]; then
  # shellcheck disable=SC1090
  . "${M2_ENV}"
  M2_ARGS=(--build-arg "CI_API_V4_URL=${CI_API_V4_URL}" --build-arg "GITLAB_GROUP_ID=${GITLAB_GROUP_ID}")
else
  echo "WARN: ${M2_ENV} missing — Java builds will fail to resolve net.hugmesh:*; run 'make stack-m2-bootstrap' first" >&2
fi

# ── assert every Java checkout can actually SEE the private registry ──────────
#
# WHY THIS EXISTS. The three Java images depend on org-private net.hugmesh:*
# artifacts that are not on Maven Central. Nothing in the repos themselves knows
# about the local m2 registry — scripts/patch-stack-src.sh injects that wiring
# into ./.stack-src (a settings.xml `-s` thread for the eight BFF/federation
# repos, a whole ARG+settings injection for hugmesh-gateway, and a same-id
# mirror that neutralises Maven 3.9's http-blocker so a plain-HTTP registry
# resolves at all).
#
# THAT WIRING IS FRAGILE IN ONE SPECIFIC WAY, and it bit this lane on
# 2026-08-21: the patcher's "already patched" markers live in TRACKED files
# (Dockerfile, settings.xml), so any `git pull`/reset of a .stack-src checkout
# silently reverts every injection. The untracked artefact it wrote
# (hugmesh-local-settings.xml) SURVIVES the reset, so the tree looks patched to
# a human while being entirely unpatched to maven. Nine checkouts were in that
# state at once and nothing reported it.
#
# The symptom is maximally misleading — an ELEVEN MINUTE build that dies with
#   Could not find artifact net.hugmesh:hugmesh-commons:jar:2.1.0 in central
# naming only Maven Central, never the local registry, because `-s` was never
# threaded in and the registry was therefore never consulted. It reads like a
# broken dependency; it is a broken checkout.
#
# So: check the wiring in milliseconds and say exactly which command repairs it.
# Positive markers only — a checkout is wired iff its Dockerfile actually threads
# a settings file into maven AND that file exists on disk.
assert_maven_wired() { # <ctx> <repo>
  # NB: separate statements, not one `local a=.. b="${a}".. `. bash 5.3 localises
  # every name in a `local` list BEFORE running any assignment, so a later item
  # referencing an earlier one dies with "unbound variable" under `set -u`.
  local ctx="$1" repo="$2" settings=""
  local df="${ctx}/Dockerfile"
  # Comment lines are ignored: a header that merely MENTIONS the patcher's file name
  # (hugmesh-actions' does) must not be read as the Dockerfile threading it.
  if grep -v '^[[:space:]]*#' "${df}" | grep 'hugmesh-local-settings.xml' >/dev/null; then
    settings="${ctx}/hugmesh-local-settings.xml"      # patcher-injected (gateway)
  elif grep -v '^[[:space:]]*#' "${df}" | grep -E -- '-s[[:space:]]+settings\.xml|settings=settings\.xml' >/dev/null; then
    settings="${ctx}/settings.xml"                    # committed (BFF siblings)
  else
    echo "${repo}: Dockerfile threads NO maven settings file, so the private" >&2
    echo "  net.hugmesh:* artifacts can only be looked for on Maven Central and the" >&2
    echo "  build will fail ~11 minutes from now with a misleading 'not in central'." >&2
    echo "  The .stack-src patches were reverted by a git update. Repair with:" >&2
    echo "      bash scripts/patch-stack-src.sh" >&2
    exit 2
  fi
  [ -f "${settings}" ] || {
    echo "${repo}: Dockerfile threads $(basename "${settings}") but that file is missing." >&2
    echo "  Repair with: bash scripts/patch-stack-src.sh" >&2
    exit 2
  }
  # Maven 3.9 ships a `maven-default-http-blocker` mirror that refuses EVERY
  # plain-http repository. The local registry container is plain http by design,
  # so a same-id override must be present or resolution dies even though the
  # repo IS declared. Only assert this when the registry we are pointing at is
  # actually http:// — an https registry (real GitLab CI) needs no override, and
  # demanding one there would be a false alarm.
  case "${CI_API_V4_URL:-}" in
    http://*)
      grep -q 'maven-default-http-blocker' "${settings}" || {
        echo "${repo}: $(basename "${settings}") has no maven-default-http-blocker override," >&2
        echo "  but CI_API_V4_URL=${CI_API_V4_URL} is plain http — maven 3.9 will refuse it." >&2
        echo "  Repair with: bash scripts/patch-stack-src.sh" >&2
        exit 2
      } ;;
  esac
}

# repo dir (under STACK_SRC) -> rendered image ref. Tags mirror the manifests:
# kustomize rewrites first-party images to :main, and the hugmesh-gateway chart
# values say :main. java=1 marks the builds that need the m2 registry args.
IMAGES=(
  "hugmesh-gateway=${REGISTRY}/hugmesh-gateway:main=java"
  "hugmesh-user-bff-api=${REGISTRY}/hugmesh-user-bff-api:main=java"
  "hugmesh-admin-bff-api=${REGISTRY}/hugmesh-admin-bff-api:main=java"
  "hugmesh-host-shell=${REGISTRY}/hugmesh-host-shell:main="
  "hugmesh-login-ui=${REGISTRY}/hugmesh-login-ui:main="
  "hugmesh-matrix-ui=${REGISTRY}/hugmesh-matrix-ui:main="
  "hugmesh-mastodon-ui=${REGISTRY}/hugmesh-mastodon-ui:main="
  "hugmesh-admin-ui=${REGISTRY}/hugmesh-admin-ui:main="
  # ── /user/** self-service (profile, preferences, PASSWORD CHANGE) ──────────
  # Added with apps/47-user-ui.yaml in bootstrap-kind.sh's SSO_APPS. Before that
  # the profile was ROUTED but never DEPLOYED on kind: apps/20-gateway-fe.yaml
  # applies `- id: user-ui / uri: http://hugmesh-user-ui.hugmesh-frontend…:80 /
  # path: /user/**` unconditionally, so /user/** resolved to a Service with no
  # endpoints while /bff/user/** answered curl perfectly. Building the image is
  # half of the fix; the Application is the other half and neither works alone.
  "hugmesh-user-ui=${REGISTRY}/hugmesh-user-ui:main="
  # federation-api — the vanity/public-profile publish target a profile save calls
  # when Public is turned on (apps/29-federation-api.yaml, with its DB at
  # apps/28-federation-db.yaml).
  "hugmesh-federation-api=${REGISTRY}/hugmesh-federation-api:main=java"
  # ── The services the KIND_ADDONS rows put on a cluster (bootstrap-kind.sh) ─────
  # Each row there (mod, wiki, forum, remote-fragment, mesh, ...) deploys an
  # Application whose image has to exist on the node. Before these were listed here
  # the only way to get them was to retag the Docker lane's images by hand, which a
  # clean `make kind-images` could never reproduce.
  "hugmesh-mod-bff-api=${REGISTRY}/hugmesh-mod-bff-api:main=java"
  "hugmesh-discord-bridge=${REGISTRY}/hugmesh-discord-bridge:main="
  "hugmesh-mod-ui=${REGISTRY}/hugmesh-mod-ui:main="
  "hugmesh-wiki-bff-api=${REGISTRY}/hugmesh-wiki-bff-api:main=java"
  "hugmesh-wiki-ui=${REGISTRY}/hugmesh-wiki-ui:main="
  "hugmesh-forum-bff-api=${REGISTRY}/hugmesh-forum-bff-api:main=java"
  "hugmesh-forum-ui=${REGISTRY}/hugmesh-forum-ui:main="
  "hugmesh-remote-fragment=${REGISTRY}/hugmesh-remote-fragment:main=java"
  "hugmesh-mesh-bff-api=${REGISTRY}/hugmesh-mesh-bff-api:main=java"
  "hugmesh-character-forge-bff-api=${REGISTRY}/hugmesh-character-forge-bff-api:main=java"
  "hugmesh-character-studio-ui=${REGISTRY}/hugmesh-character-studio-ui:main="
  # ── The rest of KIND_ADDONS=all that builds straight from a repo's own Dockerfile ──
  # (before these were listed, hugmesh-api/tube/owncast/phpbb/the service-catalog UI sat in
  # ImagePullBackOff on a whole-mesh lane: the node has no registry to pull them from).
  "hugmesh-actions=${REGISTRY}/hugmesh-actions:main=java"
  "hugmesh-tube-bff-api=${REGISTRY}/hugmesh-tube-bff-api:main=java"
  "hugmesh-tube-ui=${REGISTRY}/hugmesh-tube-ui:main="
  "hugmesh-owncast-bff-api=${REGISTRY}/hugmesh-owncast-bff-api:main=java"
  "hugmesh-owncast-ui=${REGISTRY}/hugmesh-owncast-ui:main="
  "hugmesh-superadmin-service-catalog-ui=${REGISTRY}/hugmesh-superadmin-service-catalog-ui:main="
  # phpBB with the headless hugmesh/forumapi extension is the forum-api repo's Dockerfile.
  "hugmesh-forum-api=${REGISTRY}/hugmesh-forum-api:main="
)

# ONLY=<repo>[,<repo>...] — rebuild a SUBSET instead of all of them.
#
# Why this exists: iterating on one UI defect meant rebuilding every image,
# including the Java ones, which dominates the loop and has nothing to do
# with the change. `make kind-images ONLY=hugmesh-host-shell` rebuilds and
# reloads just that one.
#
# FAIL-CLOSED on an unknown name. The tempting implementation — filter and carry
# on — turns a typo into a build that loads NOTHING and still exits 0, so the
# cluster keeps serving the old image while the operator believes they just
# shipped a fix. That failure is silent and expensive; an error is neither.
if [ -n "${ONLY:-}" ]; then
  known=()
  for triple in "${IMAGES[@]}"; do known+=("${triple%%=*}"); done
  selected=()
  IFS=',' read -r -a wanted <<< "${ONLY}"
  for want in "${wanted[@]}"; do
    want="$(echo "${want}" | tr -d '[:space:]')"
    [ -n "${want}" ] || continue
    hit=""
    for triple in "${IMAGES[@]}"; do
      [ "${triple%%=*}" = "${want}" ] && { selected+=("${triple}"); hit=1; break; }
    done
    [ -n "${hit}" ] || {
      echo "ONLY: unknown image '${want}'. Known: ${known[*]}" >&2; exit 2; }
  done
  [ "${#selected[@]}" -gt 0 ] || { echo "ONLY was set but selected nothing" >&2; exit 2; }
  IMAGES=("${selected[@]}")
  # Say what is NOT being rebuilt: a partial build that reads like a full one is
  # how a stale sibling image gets blamed on the change under test.
  echo "==> ONLY=${ONLY}: building ${#IMAGES[@]} of ${#known[@]} image(s)."
  echo "    NOT rebuilt (the cluster keeps whatever it already has):"
  for k in "${known[@]}"; do
    skip=1
    for triple in "${IMAGES[@]}"; do [ "${triple%%=*}" = "${k}" ] && skip=""; done
    [ -n "${skip}" ] && echo "      ${k}"
  done
fi

for triple in "${IMAGES[@]}"; do
  repo="${triple%%=*}"
  rest="${triple#*=}"
  ref="${rest%=*}"
  kind_flag="${rest##*=}"
  ctx="${STACK_SRC}/${repo}"
  [ -d "${ctx}" ] || { echo "source ${ctx} missing — run 'make stack-clone'" >&2; exit 1; }
  echo "==> Building ${ref} from ${ctx}"
  if [ "${kind_flag}" = "java" ]; then
    assert_maven_wired "${ctx}" "${repo}"
    docker build "${BUILD_NET_ARGS[@]}" "${M2_ARGS[@]}" -t "${ref}" "${ctx}"
  else
    docker build "${BUILD_NET_ARGS[@]}" -t "${ref}" "${ctx}"
  fi
done

for triple in "${IMAGES[@]}"; do
  rest="${triple#*=}"
  ref="${rest%=*}"
  echo "==> kind load ${ref} -> ${CLUSTER_NAME}"
  kind load docker-image "${ref}" --name "${CLUSTER_NAME}"
done

# ── The games + api-docs add-ons (KIND_ADDONS=games, docs-ui) ─────────────────────────
# Their manifests pin PUBLISHED images (the games backend by digest), which a source
# build cannot reproduce, so those are pulled and retagged to the ref the manifest
# renders. games-ui is not published anywhere, so it is built from the games checkout
# (its Dockerfile and build context are the games-ui/ directory of the games repo).
# Skipped under ONLY=, which selects from IMAGES above.
if [ -z "${ONLY:-}" ]; then
  PULLED=(
    "ghcr.io/hugmesh/hugmesh-games/backend@sha256:15320f6e46ba2e97eb11d406457eb56031adef7089d99186cf9839b9c75bc42d=${REGISTRY}/hugmesh-games/backend:sha-eaf2e1a43e94"
    "ghcr.io/hugmesh/hugmesh-games/frontend:main=${REGISTRY}/hugmesh-games/frontend:main"
    "ghcr.io/hugmesh/hugmesh-api-docs:main=${REGISTRY}/hugmesh-api-docs:main"
  )
  for pair in "${PULLED[@]}"; do
    src="${pair%%=*}"; dst="${pair#*=}"
    echo "==> pull ${src} -> ${dst}"
    docker pull -q "${src}" >/dev/null
    docker tag "${src}" "${dst}"
    kind load docker-image "${dst}" --name "${CLUSTER_NAME}"
  done
  # character-forge's UI is the frontend/ subdirectory of the BFF repo (one multi-surface repo).
  if [ -d "${STACK_SRC}/hugmesh-character-forge-bff-api/frontend" ]; then
    echo "==> Building ${REGISTRY}/hugmesh-character-forge-ui:main from the forge repo's frontend/"
    docker build "${BUILD_NET_ARGS[@]}" -t "${REGISTRY}/hugmesh-character-forge-ui:main" \
      "${STACK_SRC}/hugmesh-character-forge-bff-api/frontend"
    kind load docker-image "${REGISTRY}/hugmesh-character-forge-ui:main" --name "${CLUSTER_NAME}"
  fi
  if [ -d "${STACK_SRC}/hugmesh-games/games-ui" ]; then
    echo "==> Building ${REGISTRY}/hugmesh-games/games-ui:main from ${STACK_SRC}/hugmesh-games/games-ui"
    docker build "${BUILD_NET_ARGS[@]}" -t "${REGISTRY}/hugmesh-games/games-ui:main" \
      "${STACK_SRC}/hugmesh-games/games-ui"
    kind load docker-image "${REGISTRY}/hugmesh-games/games-ui:main" --name "${CLUSTER_NAME}"
  fi
fi

# ── Images whose Dockerfile lives in THIS repo (specs/cluster/manifests/*) ───────────────
# edge-ai-analysis / edge-ai-tts / attestation-server build from their manifest dir;
# headwind needs the upstream hmdm-server tree staged next to its Dockerfile (see the
# header of that Dockerfile). Skipped under ONLY= like the pulled set above, unless
# GENERATOR_IMAGES=1 asks for just this block on top of an ONLY= selection.
if [ -z "${ONLY:-}" ] || [ -n "${GENERATOR_IMAGES:-}" ]; then
  REPO_ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  MF="${REPO_ROOT_DIR}/specs/cluster/manifests"
  build_load() {  # ref context [docker build args...]
    local ref="$1" ctx="$2"; shift 2
    echo "==> Building ${ref} from ${ctx}"
    docker build "${BUILD_NET_ARGS[@]}" "$@" -t "${ref}" "${ctx}"
    kind load docker-image "${ref}" --name "${CLUSTER_NAME}"
  }
  build_load "${REGISTRY}/edge-ai-analysis:main" "${MF}/edge-ai-analysis/image"
  build_load "${REGISTRY}/edge-ai-tts:main" "${MF}/edge-ai-tts/image"
  build_load "${REGISTRY}/hugmesh-attestation-server:main" "${MF}/attestation-server" \
    -f "${MF}/attestation-server/Dockerfile"
  # headwind: stage hmdm-server at the Dockerfile's pinned commit + the Dockerfile and docker/.
  HW_STAGE="${TMPDIR:-${REPO_ROOT_DIR}}/kind-headwind-ctx"
  HW_COMMIT="$(sed -n 's/^#.*hmdm-server@\([0-9a-f]\{7,\}\).*/\1/p' "${MF}/headwind/Dockerfile" | head -1)"
  rm -rf "${HW_STAGE}"
  git clone -q https://github.com/h-mdm/hmdm-server.git "${HW_STAGE}"
  [ -z "${HW_COMMIT}" ] || git -C "${HW_STAGE}" checkout -q "${HW_COMMIT}"
  cp "${MF}/headwind/Dockerfile" "${HW_STAGE}/Dockerfile"
  cp -r "${MF}/headwind/docker" "${HW_STAGE}/docker"
  build_load "${REGISTRY}/hugmesh-headwind:main" "${HW_STAGE}"
  rm -rf "${HW_STAGE}"
fi

echo "==> All SSO-slice images loaded into kind cluster '${CLUSTER_NAME}'"

# Pods that were created before their image was loaded sit in ImagePullBackOff, and the
# kubelet's back-off can keep them there for minutes after the image arrives. Delete
# exactly those (their controllers recreate them at once, now finding the image).
# Best effort: a cluster this cannot read is reported, never a failure of the load.
if command -v kubectl >/dev/null 2>&1; then
  KCTX="kind-${CLUSTER_NAME}"
  stuck="$(kubectl --context "${KCTX}" get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{" "}{.metadata.name}{" "}{range .status.initContainerStatuses[*]}{.state.waiting.reason}{" "}{end}{range .status.containerStatuses[*]}{.state.waiting.reason}{" "}{end}{"\n"}{end}' 2>/dev/null \
    | awk '/ErrImagePull|ImagePullBackOff/ {print $1" "$2}')" || stuck=""
  if [ -n "${stuck}" ]; then
    echo "==> Restarting $(printf '%s\n' "${stuck}" | wc -l | tr -d ' ') pod(s) that were waiting for an image"
    printf '%s\n' "${stuck}" | while read -r ns pod; do
      kubectl --context "${KCTX}" -n "${ns}" delete pod "${pod}" --wait=false >/dev/null 2>&1 \
        || echo "    could not restart ${ns}/${pod} (it retries on its own)"
    done
  fi
fi
