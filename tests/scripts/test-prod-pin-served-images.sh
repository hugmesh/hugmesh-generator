#!/usr/bin/env bash
# test-prod-pin-served-images.sh — an ENV=prod build pins every first-party image the
# live cluster serves from git to --release-tag (issue #530, audit item 5).
#
# The defect this pins: prod_gate_cluster_tree rewrote `:dev` image tags in the BAKED
# tree, but ArgoCD reads only the baked apps/*.yaml and serves every manifests/**
# directory and charts/** chart from git. There most first-party images float
# (`newTag: main`), raw manifests carry `:dev`, and the gateway chart defaults to tag
# dev, so a prod mesh ran whatever main or dev pointed at. prod_gate_pin_served_images
# now writes spec.source.kustomize.images / a helm image.tag parameter into each baked
# Application.
#
# Static part (no tools): it pins, it refuses bad tags, it is idempotent, it fails on
# an Application it cannot pin, and the builders call it for ENV=prod only.
# Render part (kubectl or kustomize, and helm): every baked Application rendered the
# way ArgoCD renders it shows no first-party image on a floating tag, and the same
# render WITHOUT the pins shows some (the control). Exits 2 when it cannot render.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECK="${REPO}/tests/scripts/lib/served_image_pins.py"
GIT="${REPO}/specs/cluster"
TAG="0.5.0-beta.1"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
P=0
N=0
ok()  { printf '  PASS %s\n' "$*"; P=$((P + 1)); }
bad() { printf '  FAIL %s\n' "$*"; N=$((N + 1)); }
info() { :; }
err()  { printf 'ERR %s\n' "$*" >&2; }
# shellcheck source=scripts/_prod-gate-lib.sh
. "${REPO}/scripts/_prod-gate-lib.sh"

MARK="PROD IMAGE PINS (prod_gate_pin_served_images, #530)"
baked() {   # -> a fresh copy of specs/cluster, the way the builders bake it
    local d
    d="$(mktemp -d "${WORK}/tree.XXXXXX")"
    cp -r "${GIT}" "${d}/cluster"
    printf '%s\n' "${d}/cluster"
}
sums() { (cd "$1/apps" && cksum ./*.yaml); }

echo "== static =="
T="$(baked)"
UNPINNED="$(baked)"
if prod_gate_pin_served_images "${T}" "${GIT}" "${TAG}" 2>"${WORK}/pin.log"; then
    ok "prod_gate_pin_served_images succeeds on the shipped tree"
else bad "prod_gate_pin_served_images failed on the shipped tree: $(tail -3 "${WORK}/pin.log" | tr '\n' ' ')"; fi
n_apps="$(grep -lF -- "${MARK}" "${T}"/apps/*.yaml | wc -l)"
[ "${n_apps}" -ge 20 ] && ok "${n_apps} baked Applications carry pins" \
    || bad "only ${n_apps} baked Applications carry pins (expected the ~35 that serve floating images)"
if diff -rq "${T}/manifests" "${GIT}/manifests" >/dev/null && diff -rq "${T}/charts" "${GIT}/charts" >/dev/null; then
    ok "only apps/*.yaml change (manifests/ and charts/ are served from git)"
else bad "the pin touched the baked manifests/ or charts/, which ArgoCD never reads"; fi

# Every pin names the release tag; nothing else is a floating first-party tag in apps/.
if python3 - "${T}" "${TAG}" <<'PY'
import os, sys, yaml
tree, tag = sys.argv[1], sys.argv[2]
rc = 0
want = {
    "50-games.yaml": "hugmesh-games/frontend:" + tag,
    "40-frontend.yaml": "hugmesh/hugmesh.net:" + tag,
}
seen = set()
for fn in sorted(os.listdir(os.path.join(tree, "apps"))):
    for app in yaml.safe_load_all(open(os.path.join(tree, "apps", fn))):
        if not isinstance(app, dict) or app.get("kind") != "Application":
            continue
        src = app["spec"].get("source") or {}
        for pin in (src.get("kustomize") or {}).get("images") or []:
            if not pin.endswith(":" + tag) or "hugmesh" not in pin:
                print("  FAIL %s pins %r (not a first-party image at :%s)" % (fn, pin, tag)); rc = 1
            if fn in want and pin.endswith(want[fn]):
                seen.add(fn)
        for p in (src.get("helm") or {}).get("parameters") or []:
            if p["name"] == "image.tag":
                if p["value"] != tag:
                    print("  FAIL %s helm image.tag=%r" % (fn, p["value"])); rc = 1
                seen.add("helm:" + fn)
missing = set(want) - seen
if missing:
    print("  FAIL no pin for %s" % sorted(missing)); rc = 1
if not any(s.startswith("helm:") for s in seen):
    print("  FAIL no chart got a helm image.tag parameter (the gateway chart defaults to dev)"); rc = 1
sys.exit(rc)
PY
then ok "every pin is a first-party name at :${TAG}; games, frontend and the gateway chart are pinned"
else bad "the pins are not what ArgoCD needs (above)"; fi

before="$(sums "${T}")"
prod_gate_pin_served_images "${T}" "${GIT}" "${TAG}" 2>/dev/null
[ "$(sums "${T}")" = "${before}" ] && ok "a second run changes nothing (idempotent)" \
    || bad "a second run changed the baked Applications"

for t in '' dev main latest beta 'a/b'; do
    U="$(baked)"
    b="$(sums "${U}")"
    if prod_gate_pin_served_images "${U}" "${GIT}" "${t}" 2>/dev/null; then
        bad "release tag '${t}' was accepted"
    elif [ "$(sums "${U}")" = "${b}" ]; then ok "release tag '${t}' is refused and nothing is written"
    else bad "release tag '${t}' was refused but Applications were changed"; fi
done

# An Application it cannot pin fails the build instead of shipping a floating image.
U="$(baked)"
gw="$(grep -lE 'path: specs/cluster/charts/' "${U}"/apps/*.yaml | head -n 1)"
if [ -n "${gw}" ] && grep -qE '^    helm:[[:space:]]*$' "${gw}"; then
    awk '{ print } /^    helm:[[:space:]]*$/ && !d { print "      parameters:"; print "        - { name: other, value: x }"; d = 1 }' \
        "${gw}" > "${gw}.tmp" && mv "${gw}.tmp" "${gw}"
    if prod_gate_pin_served_images "${U}" "${GIT}" "${TAG}" 2>"${WORK}/cant.log"; then
        bad "an Application whose helm block it cannot extend passed (${gw##*/})"
    elif grep -qF "${gw##*/}" "${WORK}/cant.log"; then ok "an Application it cannot pin fails with its name (${gw##*/})"
    else bad "the failure does not name ${gw##*/}: $(tr '\n' ' ' < "${WORK}/cant.log")"; fi
else bad "found no chart-served Application with a helm block to build the cannot-pin case"; fi

# Wiring: the four cluster-tree builders call it, for ENV=prod, after rebrand_sysroot
# (names come from git, so it must see the baked Applications after the rebrand).
for b in build-x86-host-stage4.sh build-rpi5-stage4.sh build-orangepi5-stage4.sh build-orangepi4-lts-stage4.sh; do
    f="${REPO}/${b}"
    call="$(grep -nE '^[[:space:]]+prod_gate_pin_served_images "\$\{SYSROOT\}/var/lib/hugmesh/cluster" "\$\{SHARED_SPECS\}/cluster" "\$\{RELEASE_TAG\}"' "${f}" | cut -d: -f1)"
    reb="$(grep -nE '^[[:space:]]*rebrand_sysroot([[:space:]]*$|[[:space:]]+(#|\|\||&&|;))' "${f}" | tail -n 1 | cut -d: -f1)"
    if [ -z "${call}" ]; then bad "${b} never calls prod_gate_pin_served_images"; continue; fi
    guard="$(sed -n "$((call - 3)),$((call - 1))p" "${f}" | grep -cE 'if \[ "\$\{ENV\}" = "prod" \]')"
    [ "${guard}" -ge 1 ] && ok "${b}: called for ENV=prod only" || bad "${b}: the call is not under an ENV=prod check"
    if [ -n "${reb}" ] && [ "${call}" -gt "${reb}" ]; then ok "${b}: called after rebrand_sysroot"
    else bad "${b}: not called after rebrand_sysroot (call line ${call}, rebrand line ${reb:-none})"; fi
    grep -qE 'RELEASE_TAG="\$\{RELEASE_TAG:-\}"' "${f}" && ! grep -qE 'RELEASE_TAG:-\$\(date' "${f}" \
        && ok "${b}: no date default for the release tag" || bad "${b}: the release tag still has a default"
done

echo "== render (what ArgoCD applies) =="
python3 "${CHECK}" check "${T}" "${GIT}" >"${WORK}/pinned.out" 2>"${WORK}/pinned.err"
rc=$?
if [ "${rc}" -eq 2 ]; then
    cat "${WORK}/pinned.err" "${WORK}/pinned.out" | grep -E 'FATAL|RENDER-ERROR' | head -5
    echo "== test-prod-pin-served-images: ${P} passed, ${N} failed, render INCOMPLETE =="
    exit 2
fi
summ="$(grep '^SUMMARY' "${WORK}/pinned.out")"
imgs="$(sed -n 's/.*images=\([0-9]*\).*/\1/p' <<<"${summ}")"
if [ "${rc}" -eq 0 ] && [ "${imgs:-0}" -ge 20 ]; then
    ok "pinned tree: ${imgs} first-party images render, none on a floating tag"
else
    bad "pinned tree: ${summ}"
    grep '^FLOATING' "${WORK}/pinned.out" | head -20 | sed 's/^/    /'
fi
grep '^PINNED' "${WORK}/pinned.out" | grep -vF ":${TAG}" | grep -vE '@sha256:|:sha-' | sed 's/^/    other pin: /' | head -10

# Control: the same render without the pins must report floating images, or the
# check above proves nothing.
python3 "${CHECK}" check "${UNPINNED}" "${GIT}" >"${WORK}/unpinned.out" 2>&1
rc=$?
fl="$(grep -c '^FLOATING' "${WORK}/unpinned.out")"
if [ "${rc}" -eq 1 ] && [ "${fl}" -ge 20 ]; then
    ok "control: without the pins ${fl} first-party images render on a floating tag"
else bad "control: the unpinned tree reported ${fl} floating images (rc=${rc}); the render check is vacuous"; fi

echo "== test-prod-pin-served-images: ${P} passed, ${N} failed =="
[ "${N}" -eq 0 ]
