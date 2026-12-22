#!/usr/bin/env bash
# _prod-gate-lib.sh — the ONE implementation of the ENV=prod clean-up of a baked
# cluster GitOps tree, sourced by every stage4 builder that bakes that tree
# (build-x86-host-stage4.sh, build-rpi5-stage4.sh, and the Orange Pi node builders,
# which run the Pi builder's gate_env_apps through scripts/_node-role-lib.sh).
#
# WHY THIS FILE EXISTS. Until this change the prune of the ENV=test e2e harness and
# the static prod-hygiene self-check lived only in build-x86-host-stage4.sh
# (rewrite_prod_image_tags). The Pi builder's gate_env_apps pruned only the LAN
# wildcard-DNS app for ENV=prod, so an ENV=prod Pi or Orange Pi image shipped
# apps/99-test-runner.yaml (labelled hugmesh.net/tier: test, automated prune +
# selfHeal), apps/00-app-of-apps-waved.yaml and manifests/test-runner/, and nothing
# failed the build. bootstrap.sh applies every baked apps/*.yaml, so the test
# harness Application was created on a production cluster; the only thing in its
# way was the Kyverno tier:test rule, which is itself applied in the same loop.
#
# NO `set -e` here: the caller owns its shell options. One `local` per assignment
# (bash 5.3 localises a whole `local a=$1 b=$a` list before assigning).

# prod_gate_validate_release_tag <tag>
#   rc=0 when <tag> is a pinned image tag ENV=prod may pin first-party :dev images
#   to: non-empty, only letters, digits, '.', '_' and '-', and not one of the
#   floating names dev / main / latest / beta. rc=1 (with a message) otherwise.
#   Empty is refused with its own message: ENV=prod has no default tag (#530), the
#   build must name a published one with --release-tag (e.g. 0.5.0-beta.1).
#   Every builder calls it right after argument parsing when ENV=prod, so a bad
#   --release-tag fails in seconds, not after the emerge phase; prod_gate_cluster_tree
#   calls it again at gate time (fail closed if a caller skipped the early check).
#   ACCEPTED-SET NOTE: before this lib, build-x86-host-stage4.sh accepted ANY
#   --release-tag unchecked (it was pasted into a sed replacement). It now refuses
#   '+', '/', spaces and every other character outside [A-Za-z0-9._-] for ENV=prod.
#   None of those is valid in an OCI image tag, so no working prod build is lost.
#   ENV=test builds never use the tag and are not checked.
prod_gate_validate_release_tag() {
    local tag="${1-}"
    case "${tag}" in
        '')
            _prod_gate_err "ENV=prod needs --release-tag TAG: the published release every first-party image is pinned to (e.g. 0.5.0-beta.1); there is no default"
            return 1 ;;
        *[!A-Za-z0-9._-]*|dev|main|latest|beta)
            _prod_gate_err "release tag '${tag}' is not a pinned tag (letters, digits, . _ - only; not dev/main/latest/beta)"
            return 1 ;;
    esac
    return 0
}

# prod_gate_cluster_tree <cluster-tree> <release-tag> <hygiene-script>
#   For an ENV=prod image, over the BAKED tree only (never the repo):
#   1. pin first-party floating `:dev` image tags to <release-tag>;
#   2. prune the ENV=test e2e harness wave (apps/99-test-runner.yaml,
#      apps/00-app-of-apps-waved.yaml, manifests/test-runner/);
#   3. run <hygiene-script> --static over the tree.
#   Returns 0 when the tree is clean, 1 when the self-check fails or cannot run
#   (FAIL CLOSED: a prod image whose hygiene was never checked is not clean).
#   A missing tree is a no-op (0), the same as gate_env_apps.
#   Uses info/err when the caller defines them, plain stderr otherwise.
prod_gate_cluster_tree() {
    local tree="${1:?prod_gate_cluster_tree: cluster tree required}"
    local tag="${2:?prod_gate_cluster_tree: release tag required}"
    local hygiene="${3:?prod_gate_cluster_tree: hygiene script required}"
    [ -d "${tree}" ] || return 0
    prod_gate_validate_release_tag "${tag}" || return 1

    local n=0
    local f
    while IFS= read -r -d '' f; do
        # Any first-party image (its repo path contains 'hugmesh') tagged :dev ->
        # :<tag>. The repo-path class EXCLUDES ':' so the match stops before the
        # tag (first-party image paths carry no registry port).
        if grep -qE 'image:[[:space:]]*[^[:space:]:]*hugmesh[^[:space:]:]*:dev([[:space:]]|$)' "${f}" 2>/dev/null; then
            sed -i -E "s#(image:[[:space:]]*[^[:space:]:]*hugmesh[^[:space:]:]*):dev([[:space:]]|\$)#\\1:${tag}\\2#g" "${f}" || return 1
            n=$((n + 1))
        fi
    done < <(find "${tree}" -type f \( -name '*.yaml' -o -name '*.yml' \) -print0 2>/dev/null)
    _prod_gate_info "ENV=prod: pinned first-party :dev image tags -> :${tag} in ${n} file(s)"

    rm -f "${tree}/apps/99-test-runner.yaml" "${tree}/apps/00-app-of-apps-waved.yaml" || return 1
    rm -rf "${tree}/manifests/test-runner" || return 1
    _prod_gate_info "ENV=prod: pruned the test-runner wave (apps/99-test-runner.yaml, apps/00-app-of-apps-waved.yaml, manifests/test-runner) from the baked tree"

    if [ ! -f "${hygiene}" ]; then
        _prod_gate_err "ENV=prod: prod-hygiene gate script not found at ${hygiene}; refusing to build a prod image whose tree was never checked"
        return 1
    fi
    if bash "${hygiene}" --static "${tree}"; then
        _prod_gate_info "ENV=prod: prod-hygiene static gate PASSED on the baked tree"
        return 0
    fi
    _prod_gate_err "ENV=prod: prod-hygiene static gate FAILED on the baked tree (a dev-only server, test harness or floating :dev tag survived); refusing to build a prod image"
    return 1
}

# prod_gate_pin_served_images <baked-cluster-tree> <git-cluster-tree> <release-tag>
#   ENV=prod, issue #530. prod_gate_cluster_tree pins `:dev` in the BAKED tree, but
#   ArgoCD serves every manifests/** directory and charts/** from git, where the
#   first-party images float: most kustomizations set `newTag: main`, raw manifests
#   carry `:dev`, and the gateway chart defaults to tag dev. This writes the pin where
#   ArgoCD reads it, into each baked Application:
#     - a kustomize source gets spec.source.kustomize.images "<name>:<tag>" for every
#       first-party image (a name with "hugmesh" in it) on a floating tag (dev, main,
#       latest, beta or none) and with no digest. ArgoCD runs `kustomize edit set image`
#       with it, which keeps a newName the directory's kustomization already sets.
#       For a ../<sibling> directory the kustomization lists, the name is the one that
#       sibling's own images: rewrite produces, since the parent's transformer sees it.
#     - an in-repo chart whose default image tag is floating gets helm parameter
#       image.tag=<tag>.
#   Image names come from <git-cluster-tree>, the unbaked copy, because ArgoCD matches
#   them against git and rebrand_sysroot rewrites registry names in the baked tree; so
#   this runs AFTER rebrand_sysroot. Fails (rc=1) on an Application it cannot pin, so a
#   prod image never ships a floating first-party image unnoticed. Idempotent on the
#   marker. Pinned by tests/scripts/test-prod-pin-served-images.sh.
prod_gate_pin_served_images() {
    local tree="${1:?prod_gate_pin_served_images: baked cluster tree required}"
    local git="${2:?prod_gate_pin_served_images: git cluster tree required}"
    local tag="${3-}"   # validated below: an empty tag gets the needs --release-tag message
    [ -d "${tree}/apps" ] || return 0
    prod_gate_validate_release_tag "${tag}" || return 1
    local marker="PROD IMAGE PINS (prod_gate_pin_served_images, #530)"
    local app path dir names blk nm n=0 rc=0
    for app in "${tree}"/apps/*.yaml; do
        [ -f "${app}" ] || continue
        grep -qF -- "${marker}" "${app}" && continue
        path="$(sed -n -E 's#^    path:[[:space:]]+specs/cluster/(manifests|charts)/([^[:space:]]+)[[:space:]]*$#\1/\2#p' "${app}" | head -n 1)"
        [ -n "${path}" ] || continue
        dir="${git}/${path}"
        [ -d "${dir}" ] || continue
        case "${path}" in
        charts/*)
            local ctag
            ctag="$(awk '/^image:/{f=1;next} f && /^[^[:space:]]/{f=0} f && /^  tag:/{print; exit}' "${dir}/values.yaml" 2>/dev/null)"
            [[ "${ctag}" =~ ^\ \ tag:[[:space:]]*\"?(dev|main|latest|beta)?\"?[[:space:]]*(#.*)?$ ]] || continue
            if ! grep -qE '^    helm:[[:space:]]*$' "${app}" || grep -qE '^      parameters:' "${app}"; then
                _prod_gate_err "ENV=prod: ${app##*/} serves ${path} (a floating default image tag) but its helm block cannot take an image.tag parameter here"
                rc=1; continue
            fi
            blk="      # ${marker}: the chart's default image tag floats.
      parameters:
        - { name: image.tag, value: \"${tag}\" }"
            BLK="${blk}" awk '!d && /^    helm:[[:space:]]*$/ { print; print ENVIRON["BLK"]; d=1; next } { print }' \
                "${app}" > "${app}.tmp" && mv "${app}.tmp" "${app}" || return 1
            n=$((n + 1)) ;;
        manifests/*)
            names="$(_prod_gate_floating_images "${dir}" top; \
                     for sib in $(_prod_gate_kz_siblings "${dir}"); do _prod_gate_floating_images "${dir}/${sib}" sibling; done)"
            names="$(printf '%s\n' "${names}" | sed '/^$/d' | sort -u)"
            [ -n "${names}" ] || continue
            if [ ! -f "${dir}/kustomization.yaml" ] || grep -qE '^      images:' "${app}" \
               || ! grep -qE '^  source:[[:space:]]*$' "${app}" || grep -qE '^    (helm|directory):' "${app}"; then
                _prod_gate_err "ENV=prod: ${app##*/} serves floating first-party images from ${path} but has no kustomize source this can pin"
                rc=1; continue
            fi
            blk="      # ${marker}: first-party images on a floating tag in git.
      images:"
            while IFS= read -r nm; do
                blk="${blk}
        - \"${nm}:${tag}\""
            done <<<"${names}"
            if grep -qE '^    kustomize:[[:space:]]*$' "${app}"; then
                BLK="${blk}" awk '!d && /^    kustomize:[[:space:]]*$/ { print; print ENVIRON["BLK"]; d=1; next } { print }' \
                    "${app}" > "${app}.tmp" && mv "${app}.tmp" "${app}" || return 1
            else
                BLK="    kustomize:
${blk}" awk '!d && /^    path:[[:space:]]+specs\/cluster\/manifests\// { print; print ENVIRON["BLK"]; d=1; next } { print }' \
                    "${app}" > "${app}.tmp" && mv "${app}.tmp" "${app}" || return 1
            fi
            n=$((n + 1)) ;;
        esac
    done
    _prod_gate_info "ENV=prod: pinned the served first-party images to :${tag} in ${n} baked Application(s)"
    return "${rc}"
}

# _prod_gate_kz_images <kustomization.yaml> -> "name|newName|newTag|digest" per images:
#   entry, flow (- { name: a, newTag: b }) or block (- name: a / newTag: b) form.
_prod_gate_kz_images() {
    [ -f "$1" ] || return 0
    awk '
        function val(s) { sub(/^[^:]*:[[:space:]]*/, "", s); gsub(/["'\'']/, "", s); sub(/[[:space:]]*(#.*)?$/, "", s); return s }
        function out() { if (nm != "") print nm "|" nn "|" nt "|" dg; nm = nn = nt = dg = "" }
        /^images:[[:space:]]*$/ { f = 1; next }
        f && /^[^[:space:]#-]/ { out(); f = 0 }
        !f { next }
        /^[[:space:]]*#/ { next }
        /^[[:space:]]*-[[:space:]]*\{/ {
            out(); l = $0; sub(/^[^{]*\{/, "", l); sub(/\}.*$/, "", l)
            k = split(l, kv, ",")
            for (i = 1; i <= k; i++) {
                p = kv[i]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", p)
                key = p; sub(/:.*/, "", key); v = val(p)
                if (key == "name") nm = v; else if (key == "newName") nn = v
                else if (key == "newTag") nt = v; else if (key == "digest") dg = v
            }
            out(); next
        }
        /^[[:space:]]*-[[:space:]]*name:/ { out(); nm = val($0); next }
        /^[[:space:]]+newName:/ { nn = val($0); next }
        /^[[:space:]]+newTag:/  { nt = val($0); next }
        /^[[:space:]]+digest:/  { dg = val($0); next }
        END { out() }' "$1"
}

# _prod_gate_kz_siblings <dir> -> the ../<name> resources its kustomization lists
_prod_gate_kz_siblings() {
    [ -f "$1/kustomization.yaml" ] || return 0
    sed -n -E 's#^[[:space:]]*-[[:space:]]+(\.\./[A-Za-z0-9._-]+)/?[[:space:]]*(\#.*)?$#\1#p' "$1/kustomization.yaml"
}

# _prod_gate_floating_images <dir> top|sibling -> the names a parent images: entry must
#   use to pin every first-party image of <dir> that renders on a floating tag.
_prod_gate_floating_images() {
    local d="$1" mode="$2" e nm nn nt dg raw rt
    local kz="${d}/kustomization.yaml"
    local listed=""
    while IFS='|' read -r nm nn nt dg; do
        [ -n "${nm}" ] || continue
        listed="${listed}
${nm}"
        case "${nm}${nn}" in *hugmesh*) ;; *) continue ;; esac
        [ -z "${dg}" ] || continue
        if [ -z "${nt}" ]; then
            # no newTag: the raw manifests' tag decides; handled below by name
            continue
        fi
        case "${nt}" in dev|main|latest|beta) ;; *) continue ;; esac
        if [ "${mode}" = sibling ] && [ -n "${nn}" ]; then printf '%s\n' "${nn}"; else printf '%s\n' "${nm}"; fi
    done < <(_prod_gate_kz_images "${kz}")
    # Raw image refs in this directory's own files.
    while IFS= read -r raw; do
        [ -n "${raw}" ] || continue
        nm="${raw%:*}"; rt="${raw##*:}"
        [ "${nm}" = "${raw}" ] && rt=""
        # An images: entry with a newTag decides this image's tag (handled above);
        # one without a newTag leaves the raw tag, which decides here.
        e="$(_prod_gate_kz_images "${kz}" | awk -F'|' -v n="${nm}" '$1 == n { print; exit }')"
        if [ -n "${e}" ]; then
            IFS='|' read -r _ nn nt dg <<<"${e}"
            [ -z "${nt}" ] && [ -z "${dg}" ] || continue
            case "${rt}" in ''|dev|main|latest|beta) ;; *) continue ;; esac
            if [ "${mode}" = sibling ] && [ -n "${nn}" ]; then printf '%s\n' "${nn}"; else printf '%s\n' "${nm}"; fi
            continue
        fi
        case "${rt}" in ''|dev|main|latest|beta) ;; *) continue ;; esac
        printf '%s\n' "${nm}"
    done < <(find "${d}" -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) ! -name kustomization.yaml -print0 \
               | xargs -0 -r sed -n -E 's#^[[:space:]-]*image:[[:space:]]*"?([^[:space:]"@]*hugmesh[^[:space:]"@]*)"?[[:space:]]*(\#.*)?$#\1#p' | sort -u)
}

_prod_gate_info() {
    if declare -F info >/dev/null; then info "$*"; else printf '%s\n' "$*" >&2; fi
}

_prod_gate_err() {
    if declare -F err >/dev/null; then err "$*"; else printf 'ERROR: %s\n' "$*" >&2; fi
}
