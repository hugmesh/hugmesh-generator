#!/usr/bin/env bash
# test-no-store-posture.sh — static regression gate for the compose lane's
# STALE-AFTER-LOGOUT header posture (wave-5 fix of the 2026-08-19 operator
# report "need to clear cache every time after log out").
#
# WHY THIS GATE EXISTS. The browser HTTP cache is keyed by URL alone, is blind to
# the session cookie, and is NOT emptied by sign-out. Any /bff/** response that a
# BFF lets a browser store is therefore replayable to the NEXT user of the same
# machine after logout — which is exactly what happened: user-bff's owner-scoped
# avatar/sticker byte serves sent `private, max-age=300` on user-independent URLs
# and the previous user's media survived sign-out until the cache was cleared by
# hand. The fix landed as UNCONDITIONAL CODE in two upstream repos:
#   • hugmesh-gateway#11    — BffJsonNoStoreWebFilter: a commit-time hook that
#     forces the Spring-Security cache-bust trio (`no-cache, no-store, max-age=0,
#     must-revalidate` + Pragma + Expires) on every /bff/** JSON response, even
#     when the upstream BFF set a weaker policy of its own.
#   • hugmesh-user-bff-api#8 — the two offending byte serves (ProfileController
#     avatar, StickerController sticker) now send CacheControl.noStore().
# Neither fix has an env knob, so nothing in compose.local.yaml can dark them
# TODAY — but this repo still owns every layer that could quietly regress the
# posture, and no test pinned any of them. This gate pins each one statically:
#
# THE REGRESSION SURFACES THIS REPO OWNS
#   (front door)  tests/stack/tls-front/*.conf terminates HTTPS ahead of the
#     fe-gateway and proxies byte-transparently. One `proxy_hide_header
#     Cache-Control` (the HSTS strip next door is exactly that shape), one
#     `add_header Cache-Control`, one `expires`, or any `proxy_cache*` /
#     `proxy_store` and the door strips or overrides the trio the gateway just
#     forced — or starts serving one user's response to another itself.
#   (compose env) the gateway/user-bff fixes are knob-less today. The day either
#     repo grows a cache knob, a `SOMETHING_CACHE_*: "..."` line in
#     compose.local.yaml is how the posture goes dark on the local mesh with
#     every unit test in both repos still green (the POISONER-lane inert-toggle
#     class). A name-pattern tripwire makes that a conscious edit HERE.
#   (build-time patcher) scripts/patch-stack-src.sh rewrites the cloned sources
#     immediately before `docker compose build`. A patch that touches the filter
#     or the trio is invisible to both repos' own test suites.
#   (the built sources) the stack builds from ${STACK_SRC}/<repo> clones, on
#     whatever branch scripts/clone-all-repos.sh checked out (GIT_REF). A clone
#     from a ref that predates the fixes rebuilds the bug with this repo
#     byte-identical — so when a clone tree is PRESENT, pin the code in it.
#
# ASSERTS
#   (1) FRONT DOOR CACHE-TRANSPARENCY, every tls-front/*.conf, non-comment lines
#       only: no proxy_hide_header / add_header of Cache-Control|Pragma|Expires
#       (the ONLY hide the door makes is the deliberate per-host HSTS strip —
#       see the comment block in default.conf), no `expires` directive, no
#       proxy_cache* / proxy_store. One pinned exception: the location that
#       answers a domain's own hug-theme.css FROM DISK may add `Cache-Control
#       "no-store"` (conf_minus_look_location; controls 5k-5n keep it that
#       narrow). Non-vacuity: discovery must find
#       default.conf, and every conf must really be a proxy front (>=1
#       non-comment proxy_pass) — a gate greping the wrong file passes nothing.
#   (2) COMPOSE CACHE-KNOB TRIPWIRE: the services that OWN the posture — every
#       gateway service (re-derived: build context basename hugmesh-gateway or a
#       *-gateway service name) and every user-bff service (context basename
#       hugmesh-user-bff-api) — set NO env var whose NAME matches
#       CACHE|NO(_)STORE, case-insensitive. Both consumer sets are re-derived
#       from compose.local.yaml itself and must include the known services, so
#       the tripwire cannot go vacuous by a rename (the (6b) lesson from
#       test-gateway-mfa-env.sh). Tripping this is not forbidden forever: it
#       means the knob's author must extend THIS gate with the deliberate
#       posture (the way the MFA trio is pinned) instead of shipping a dark or
#       weak default.
#   (3) PATCHER TRIPWIRE: scripts/patch-stack-src.sh carries no non-comment
#       reference to NoStore / no-store / Cache-Control — a build-time rewrite
#       of the posture must be made HERE, visibly, or not at all.
#   (4) SOURCE PINS, for each of ${STACK_SRC:-<repo>/.stack-src}/hugmesh-gateway
#       and .../hugmesh-user-bff-api that is PRESENT:
#         gateway  — filter/BffJsonNoStoreWebFilter.java exists, is a live
#                    @Component, still forces the exact Spring-Security trio,
#                    and still keys on the "/bff/" prefix;
#         user-bff — ProfileController.java and StickerController.java still
#                    serve their owner-scoped bytes with CacheControl.noStore().
#       An absent tree is a loud SKIP (the CI lint image has no clones);
#       REQUIRE_STACK_SRC=1 turns each SKIP into a FAIL for machines that just
#       ran scripts/clone-all-repos.sh (e.g. right before an image build).
#   (5) NEGATIVE CONTROLS on staged copies (the repo tree is NEVER mutated), one
#       per assertion family: a conf with `proxy_hide_header Cache-Control`,
#       with `add_header Cache-Control "public, max-age=300"`, with
#       `expires 5m`, and with `proxy_cache`; a compose file whose fe-gateway
#       grows a BFF_RESPONSE_CACHE_SECONDS env; a patcher that seds the trio; a
#       synthetic gateway tree with the trio weakened to max-age=300 and one
#       with the filter file deleted; a synthetic user-bff tree with one
#       noStore() dropped. Each mutator PROVES IT LANDED (exits non-zero when
#       its target text is absent) — a silently no-op'd mutator turns its
#       control into a fake pass. The synthetic source trees also serve as the
#       POSITIVE control for (4)'s predicates, so those are exercised on every
#       run even where no real clone tree exists.
#
# THE TALLY IS GUARDED: tools are preflighted (this runs under `set -uo
# pipefail` WITHOUT `-e`, so a missing binary would distort the count, not stop
# it), and MIN_CHECKS pins how many assertions must have run.
#
# Cheap: bash + python3 + PyYAML + coreutils. No docker, no network, no cluster.
set -uo pipefail

_self="${BASH_SOURCE[0]}"; _selfdir="${_self%/*}"
[ "${_selfdir}" != "${_self}" ] || _selfdir="."
HERE="$(cd "${_selfdir}" && pwd)"
REPO="$(cd "${HERE}/../.." && pwd)"
COMPOSE="${HERE}/compose.local.yaml"
TLS_FRONT_DIR="${HERE}/tls-front"
PATCHER="${REPO}/scripts/patch-stack-src.sh"
# Same default the compose file itself carries (${STACK_SRC:-../../.stack-src},
# relative to tests/stack) — i.e. .stack-src at the repo root.
STACK_SRC="${STACK_SRC:-${REPO}/.stack-src}"
GW_FILTER_REL="src/main/java/net/hugmesh/gateway/filter/BffJsonNoStoreWebFilter.java"
UBFF_SRC_REL="src/main/java/net/hugmesh/userbff"
# The exact Spring-Security trio the gateway filter forces. Byte-identical to
# CacheControlServerHttpHeadersWriter's, which is the point: a hardened response
# is indistinguishable from the platform default.
TRIO='no-cache, no-store, max-age=0, must-revalidate'
# The compose services that OWN the posture (assertion (2) re-derives both sets
# from the compose file and fails if these are not contained in what it finds).
KNOWN_GW=(hugmesh-pki-gateway hugmesh-be-gateway hugmesh-fe-gateway)
KNOWN_UBFF=(hugmesh-user-bff-api)
# Cache knobs that are DELIBERATELY pinned, "service:ENV=required-value" — the
# escape hatch assertion (2)'s own failure message names ("extend this gate with
# the knob's required value"), not a mute list. A knob here is tolerated at
# EXACTLY this value; a different value, or any knob not listed, still trips (2),
# and a pin that matches nothing fails too (a stale pin is how a tripwire goes
# quietly vacuous).
#
# HUGMESH_GATEWAY_BFF_EXCHANGE_CACHE_TTL_MS is the gateway's positive-swap cache
# for the bff_ cookie -> custody-JWT exchange. It caches an AUTHORISATION answer,
# not a RESPONSE BODY, so it is a different object from the no-store posture this
# file exists for — but it matches the CACHE|NO_?STORE name pattern, and the
# pattern is deliberately blunt. 0 = the cache is OFF, which is both the operator's
# 2026-09-16 answer on hugmesh-gateway#2 ("B: zero window now") and the strongest
# posture available, so pinning it here cannot weaken anything. Any NON-zero value
# reopens a window in which a suspended session still gets through, and this gate
# will refuse it. Parity of the same key across the compose and cluster lanes is
# hugmesh-generator#398 / tests/stack/test-gateway-auth-flag-parity.sh. The BFFs'
# OWN mirror of that cache (APP_BFF_EXCHANGE_CACHE_TTL_MS on admin-bff-api and
# mod-bff-api, decision 60 / #569) is a different key with a different guard:
# tests/scripts/test-fe-bff-route-lane-parity.sh pins it to "0" on both lanes.
PINNED_KNOBS=("hugmesh-fe-gateway:HUGMESH_GATEWAY_BFF_EXCHANGE_CACHE_TTL_MS=0")
knob_is_pinned() { # <service> <ENV> <value> -> 0 when pinned at exactly this value
  local want
  local p
  want="$1:$2=$3"
  for p in "${PINNED_KNOBS[@]}"; do [ "${p}" = "${want}" ] && return 0; done
  return 1
}

P=0; F=0
ok(){ echo "  PASS $*"; P=$((P+1)); }
bad(){ echo "  FAIL $*"; F=$((F+1)); }

# ── preflight ─────────────────────────────────────────────────────────────────
command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 missing"; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "  FAIL PyYAML missing (pip install pyyaml)"; exit 2; }
missing=""
for t in grep sed find sort tr wc mktemp cp rm mkdir; do
  command -v "${t}" >/dev/null 2>&1 || missing="${missing} ${t}"
done
[ -z "${missing}" ] || {
  echo "  FAIL required tool(s) not on PATH:${missing} — running without them would"
  echo "       distort the tally (this script deliberately does not use set -e)"; exit 2; }
for f in "${COMPOSE}" "${TLS_FRONT_DIR}/default.conf" "${PATCHER}"; do
  [ -f "${f}" ] || { echo "  FAIL missing input ${f}"; exit 2; }
done
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}" 2>/dev/null' EXIT

echo "== stale-after-logout header posture: front door + compose + source pins =="

# ── shared predicates (used by the positive assertions AND the controls) ──────
# Violating directives in one nginx conf, non-comment lines only. Matches:
#   proxy_hide_header / add_header of Cache-Control | Pragma | Expires
#   the `expires` directive
#   anything proxy_cache* (proxy_cache, _path, _valid, _bypass, ...) or proxy_store
# and deliberately does NOT match the door's one legitimate hide
# (proxy_hide_header Strict-Transport-Security).
conf_cache_violations() { # <conf> -> one matched line per violation
  conf_minus_look_location "$1" \
    | grep -viE '^[[:space:]]*#' \
    | grep -iE '(proxy_hide_header|add_header)[[:space:]]+"?(cache-control|pragma|expires)([^a-z-]|$)|^[[:space:]]*expires([[:space:]]|;)|proxy_cache|proxy_store'
}
# The deliberate exceptions (studio core/look_serving.py, theme survey item B): the
# location that answers hug-theme.css / snap-theme.css FROM DISK for a domain with its own
# look, and `location = /hug-domains.json` (the sign-in page's list of the mesh's other
# domains, from the same mount), `location = /assets/shell-options.json` (a domain's
# shell options, by Host, from the same mount) and `location ^~ /assets/pages/` (a domain's
# public static pages, by Host, from the same mount), may each say `add_header Cache-Control "no-store" always;`, the
# posture login-ui's own nginx gives that file. It is not a proxied response, so
# it cannot weaken the gateway's trio. The block is dropped from the scan ONLY
# when it never proxies (no proxy_pass) and that exact line is its only cache
# directive; any other shape is printed back and the scan judges it as usual.
conf_minus_look_location() { # <conf> -> the conf, minus a conforming theme location
  python3 - "$1" <<'PY'
import re, sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
head = re.compile(r'^\s*location\s+(?:~\s+.*-theme\\\.css\$"?|=\s+/hug-domains\.json|=\s+/assets/shell-options\.json|\^~\s+/assets/pages/)\s*\{\s*$')
cache = re.compile(r'(proxy_hide_header|add_header)\s+"?(cache-control|pragma|expires)([^a-z-]|$)'
                   r'|^\s*expires(\s|;)|proxy_cache|proxy_store', re.I)
allowed = re.compile(r'^\s*add_header\s+Cache-Control\s+"no-store"\s+always;\s*$')
out, i = [], 0
while i < len(lines):
    if head.match(lines[i]):
        depth, j = 0, i
        while j < len(lines):
            depth += lines[j].count("{") - lines[j].count("}")
            if depth == 0:
                break
            j += 1
        block = [l for l in lines[i:j + 1] if not l.lstrip().startswith("#")]
        hits = [l for l in block if cache.search(l)]
        conforming = (not any(re.match(r"\s*proxy_pass\s", l) for l in block)
                      and len(hits) == 1 and allowed.match(hits[0]))
        if not conforming:
            out.extend(lines[i:j + 1])
        i = j + 1
        continue
    out.append(lines[i])
    i += 1
print("\n".join(out))
PY
}
conf_is_proxy_front() { # <conf> — non-vacuity: the file really proxies
  grep -viE '^[[:space:]]*#' "$1" | grep -E '^[[:space:]]*proxy_pass[[:space:]]' >/dev/null
}
# Evidence for when the line above goes red. Issue #151 burned a day because a
# staged-conf FAIL carried no way to tell "the write was truncated" from "the
# pipeline reported a failure it did not have": the direct, pipeline-free hit
# count separates them on sight, and the per-stage statuses name the stage.
conf_diag() { # <conf>
  local n hits st
  n="$(wc -l < "$1" 2>/dev/null)"
  hits="$(grep -c '^[[:space:]]*proxy_pass[[:space:]]' "$1" 2>/dev/null)"
  grep -viE '^[[:space:]]*#' "$1" | grep -E '^[[:space:]]*proxy_pass[[:space:]]' >/dev/null
  st="${PIPESTATUS[*]}"
  echo "         [diag] $1: ${n:-?} line(s); proxy_pass hits read WITHOUT a pipeline:" \
       "${hits:-?}; pipeline stage statuses: ${st}"
}
# Compose audit: TSV of GW/UBFF membership rows and HIT rows for env names
# matching the cache tripwire, over an arbitrary compose file.
compose_cache_audit() { # <compose-file> -> TSV (GW\tname | UBFF\tname | HIT\tsvc\tENV)
  python3 - "$1" <<'PY'
import re, sys, yaml
doc = yaml.safe_load(open(sys.argv[1], encoding="utf-8")) or {}
svcs = doc.get("services") or {}
gw, ubff = set(), set()
for name, s in sorted(svcs.items()):
    s = s or {}
    b = s.get("build")
    ctx = (b.get("context") if isinstance(b, dict) else b) or ""
    base = str(ctx).rstrip("/").rsplit("/", 1)[-1]
    if base == "hugmesh-gateway" or name.endswith("-gateway"):
        gw.add(name)
    if base == "hugmesh-user-bff-api":
        ubff.add(name)
pat = re.compile(r"CACHE|NO_?STORE", re.I)
for name in sorted(gw | ubff):
    env = (svcs.get(name) or {}).get("environment") or {}
    # `- KEY=value` list form and the mapping form both reduce to (name, value):
    # a pinned knob is only pinned AT A VALUE, so the value is part of the row.
    if isinstance(env, list):
        items = [(str(e).split("=", 1)[0], str(e).split("=", 1)[1] if "=" in str(e) else "")
                 for e in env]
    else:
        items = [(str(k), "" if v is None else str(v)) for k, v in env.items()]
    for k, v in sorted(items):
        if pat.search(k):
            print("HIT\t%s\t%s\t%s" % (name, k, v))
for name in sorted(gw):
    print("GW\t%s" % name)
for name in sorted(ubff):
    print("UBFF\t%s" % name)
PY
}
audit_hits() { grep -E '^HIT' "$1" || true; }
audit_set() { # <tsv> <GW|UBFF> -> space-joined names
  grep -E "^$2	" "$1" | cut -f2 | sort -u | tr '\n' ' ' | sed 's/ $//'
}
contains_all() { # <haystack (space-joined)> <needle>...
  local hay=" $1 "; shift
  local n; for n in "$@"; do case "${hay}" in *" ${n} "*) ;; *) return 1;; esac; done
}
patcher_posture_refs() { # <patch-script> -> non-comment lines touching the posture
  grep -viE '^[[:space:]]*#' "$1" | grep -iE 'NoStore|no-store|Cache-Control'
}
gateway_src_problems() { # <gateway-src-dir> -> one line per problem
  local f="$1/${GW_FILTER_REL}"
  if [ ! -f "${f}" ]; then
    echo "MISSING ${GW_FILTER_REL} — the /bff JSON no-store filter is gone from the built source"
    return
  fi
  grep -qF "${TRIO}" "${f}" \
    || echo "the forced Cache-Control trio is no longer '${TRIO}' — weakened or renamed"
  grep -qF '"/bff/"' "${f}" \
    || echo 'the "/bff/" prefix key is gone — the filter no longer scopes the BFF namespace'
  grep -q '@Component' "${f}" \
    || echo "not a live @Component — the filter exists but Spring never registers it"
}
userbff_src_problems() { # <user-bff-src-dir>
  local rel
  for rel in profile/ProfileController.java character/StickerController.java; do
    local f="$1/${UBFF_SRC_REL}/${rel}"
    if [ ! -f "${f}" ]; then
      echo "MISSING ${rel} — if the controller moved, update this pin to its new home"
    elif ! grep -q 'CacheControl\.noStore()' "${f}"; then
      echo "${rel} no longer serves its owner-scoped bytes with CacheControl.noStore()"
    fi
  done
}

# ── 1) the HTTPS front door stays cache-transparent ───────────────────────────
echo "-- 1) tls-front: the door neither strips, overrides, nor caches --"
mapfile -t CONFS < <(find "${TLS_FRONT_DIR}" -maxdepth 1 -type f -name '*.conf' | sort)
case " ${CONFS[*]} " in
  *"/default.conf "*) ok "(1) conf discovery found ${#CONFS[@]} file(s) incl. default.conf" ;;
  *) bad "(1) conf discovery under tls-front/ did not find default.conf — the door check is vacuous" ;;
esac
for c in "${CONFS[@]}"; do
  conf_is_proxy_front "${c}" \
    && ok "(1) ${c##*/}: really a proxy front (has a live proxy_pass)" \
    || bad "(1) ${c##*/}: no non-comment proxy_pass — is this still the front door? The cache pins below would be checking a dead file"
  v="$(conf_cache_violations "${c}")"
  [ -z "${v}" ] \
    && ok "(1) ${c##*/}: cache-transparent (no cache hide/add/expires/proxy_cache directive)" \
    || bad "(1) ${c##*/}: CACHE DIRECTIVE AT THE DOOR: $(printf '%s' "${v}" | tr '\n' ';' | cut -c1-200) — the door must pass the gateway's no-store trio through untouched (only the HSTS hide is deliberate)"
done

# ── 2) compose: no cache knob on the services that own the posture ───────────
echo "-- 2) compose.local.yaml: cache-knob tripwire on gateway + user-bff --"
if compose_cache_audit "${COMPOSE}" > "${WORK}/audit.tsv" 2>"${WORK}/audit.err"; then
  ok "(2) compose parsed (anchors + merge keys resolved)"
else
  bad "(2) compose audit FAILED: $(tr -d '\n' <"${WORK}/audit.err" | cut -c1-300)"
fi
gw_got="$(audit_set "${WORK}/audit.tsv" GW)"
ubff_got="$(audit_set "${WORK}/audit.tsv" UBFF)"
contains_all "${gw_got}" "${KNOWN_GW[@]}" \
  && ok "(2) gateway consumers re-derived: ${gw_got}" \
  || bad "(2) gateway discovery lost a known service (got '${gw_got}', need at least: ${KNOWN_GW[*]}) — the tripwire would not be watching the real gateways"
contains_all "${ubff_got}" "${KNOWN_UBFF[@]}" \
  && ok "(2) user-bff consumer re-derived: ${ubff_got}" \
  || bad "(2) user-bff discovery lost '${KNOWN_UBFF[*]}' (got '${ubff_got}') — the tripwire would not be watching the identity-media owner"
hits="$(audit_hits "${WORK}/audit.tsv")"
# Partition, do not just count: a knob in PINNED_KNOBS at exactly its required
# value is a deliberate posture; anything else is the tripwire firing.
unpinned=""
pin_matched=0
while IFS="$(printf '\t')" read -r _tag svc envname envval; do
  [ -n "${svc:-}" ] || continue
  if knob_is_pinned "${svc}" "${envname}" "${envval}"; then
    pin_matched=$((pin_matched+1))
    ok "(2) pinned cache knob ${svc}:${envname}=${envval} — deliberate, at its required value"
  else
    unpinned="${unpinned}${svc}:${envname}=${envval} "
  fi
done <<EOF
${hits}
EOF
[ -z "${unpinned}" ] \
  && ok "(2) no UNPINNED CACHE/NO_STORE-named env var on any gateway or user-bff service (the wave-5 fixes are knob-less; nothing here can dark them)" \
  || bad "(2) CACHE KNOB APPEARED: $(printf '%s' "${unpinned}" | cut -c1-200) — a cache knob on a posture-owning service must be pinned DELIBERATELY: extend this gate with the knob's required value (the way test-gateway-mfa-env.sh pins the MFA trio), do not just delete this assertion"
[ "${pin_matched}" -eq "${#PINNED_KNOBS[@]}" ] \
  && ok "(2) all ${#PINNED_KNOBS[@]} deliberately-pinned cache knob(s) present at their required value" \
  || bad "(2) only ${pin_matched} of ${#PINNED_KNOBS[@]} pinned cache knob(s) matched (${PINNED_KNOBS[*]}) — either the knob moved/changed value or the pin is stale; a pin that matches nothing is how this tripwire goes vacuous"

# ── 3) the build-time patcher keeps its hands off the posture ─────────────────
echo "-- 3) scripts/patch-stack-src.sh: no posture rewrite at build time --"
prefs="$(patcher_posture_refs "${PATCHER}")"
[ -z "${prefs}" ] \
  && ok "(3) patch-stack-src.sh does not touch NoStore/no-store/Cache-Control" \
  || bad "(3) the stack-src patcher REWRITES the cache posture: $(printf '%s' "${prefs}" | tr '\n' ';' | cut -c1-200) — a build-time patch is invisible to both repos' test suites; make the change upstream or pin it here deliberately"

# ── 4) source pins, where the built tree exists ───────────────────────────────
echo "-- 4) built sources under ${STACK_SRC} (SKIP when absent; REQUIRE_STACK_SRC=1 to force) --"
src_pin() { # <label> <dir> <problems-fn>
  local label="$1" dir="$2" fn="$3" probs
  if [ -d "${dir}" ]; then
    probs="$("${fn}" "${dir}")"
    [ -z "${probs}" ] \
      && ok "(4) ${label}: the built source still carries the no-store fix" \
      || bad "(4) ${label}: $(printf '%s' "${probs}" | tr '\n' ';') — the compose lane would REBUILD the stale-after-logout bug (cloned ref predates the fix, or it was patched out)"
  elif [ "${REQUIRE_STACK_SRC:-0}" = "1" ]; then
    bad "(4) ${label}: ${dir} ABSENT with REQUIRE_STACK_SRC=1 — this run declared the source pin load-bearing (run scripts/clone-all-repos.sh first)"
  else
    echo "  SKIP (4) ${label}: ${dir} not present — the source pin only runs where the"
    echo "        clone tree exists (set REQUIRE_STACK_SRC=1 after clone-all-repos.sh"
    echo "        to make this a FAIL instead)."
  fi
}
src_pin "hugmesh-gateway"      "${STACK_SRC}/hugmesh-gateway"      gateway_src_problems
src_pin "hugmesh-user-bff-api" "${STACK_SRC}/hugmesh-user-bff-api" userbff_src_problems

# ── 5) negative controls (staged copies; the repo tree is never mutated) ──────
echo "-- 5) negative controls: every assertion must bite --"
mut_ok() { # <rc> <label>
  [ "$1" -eq 0 ] && return 0
  bad "($2) MUTATOR DID NOT LAND (target text absent) — control NOT exercised, so the assertion it guards is unproven"
  return 1
}
# The insertion anchor every conf mutant uses. Server-block scope, present today;
# the mutators fail loudly if it ever moves.
CONF_ANCHOR='    client_max_body_size 100m;'

stage_conf_with() { # <name> <directive> -> echoes staged conf path, rc from mutator
  local d="${WORK}/conf-$1"; mkdir -p "${d}"
  cp "${TLS_FRONT_DIR}/default.conf" "${d}/default.conf"
  python3 - "${d}/default.conf" "${CONF_ANCHOR}" "$2" <<'PY'
import sys
p, anchor, directive = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding="utf-8").read()
if anchor + "\n" not in s:
    raise SystemExit("conf mutator: anchor line not found: %r" % anchor)
open(p, "w", encoding="utf-8").write(
    s.replace(anchor + "\n", anchor + "\n    " + directive + "\n", 1))
PY
  local rc=$?
  echo "${d}/default.conf"
  return "${rc}"
}
for ctl in \
  '5a|proxy_hide_header Cache-Control;|hide of Cache-Control' \
  '5b|add_header Cache-Control "public, max-age=300";|added weak Cache-Control' \
  '5c|expires 5m;|expires directive' \
  '5d|proxy_cache STATIC;|proxy_cache at the door' ; do
  IFS='|' read -r tag directive what <<< "${ctl}"
  mconf="$(stage_conf_with "${tag}" "${directive}")"; MRC=$?
  if mut_ok "${MRC}" "${tag}"; then
    if [ -n "$(conf_cache_violations "${mconf}")" ]; then
      ok "(${tag}) conf check bites: ${what} FAILS it"
    else
      bad "(${tag}) CONF CHECK VACUOUS: it passed a conf carrying '${directive}'"
    fi
    # ...and the mutant must still look like the front door, so the violation
    # (not a broken stage) is what the predicate saw.
    conf_is_proxy_front "${mconf}" \
      && ok "(${tag}) staged conf still a proxy front — the mutation is isolated" \
      || { bad "(${tag}) staged conf lost its proxy_pass — control did not isolate the cache directive"
           conf_diag "${mconf}"; }
  fi
done

# 5k-5n) the look location's no-store exception is exactly as wide as it says:
# it does not leak to the server or to `/`, it is lost the moment the block
# proxies, and it covers no second cache directive.
LOOK_ANCHOR='        try_files /${hug_look_file}-theme.css @gateway;'
grep -qF "${LOOK_ANCHOR}" "${TLS_FRONT_DIR}/default.conf" \
  && ok "(5k-n) the look location's anchor line is in default.conf (controls are not vacuous)" \
  || bad "(5k-n) LOOK ANCHOR MISSING from default.conf: '${LOOK_ANCHOR}' — the look-location controls below would stage nothing"
stage_look_with() { # <name> <directive> -> staged conf path (directive inside the look location)
  local d="${WORK}/conf-$1"; mkdir -p "${d}"
  cp "${TLS_FRONT_DIR}/default.conf" "${d}/default.conf"
  python3 - "${d}/default.conf" "${LOOK_ANCHOR}" "$2" <<'PY'
import sys
p, anchor, directive = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(p, encoding="utf-8").read()
if anchor + "\n" not in s:
    raise SystemExit("look mutator: anchor line not found: %r" % anchor)
open(p, "w", encoding="utf-8").write(
    s.replace(anchor + "\n", anchor + "\n        " + directive + "\n", 1))
PY
  local rc=$?
  echo "${d}/default.conf"
  return "${rc}"
}
mconf="$(stage_conf_with 5k 'add_header Cache-Control "no-store" always;')"; MRC=$?
if mut_ok "${MRC}" 5k; then
  [ -n "$(conf_cache_violations "${mconf}")" ] \
    && ok "(5k) the no-store exception does not leak to server level: a server-wide no-store FAILS it" \
    || bad "(5k) EXCEPTION LEAKS: a server-level add_header Cache-Control no-store passed"
fi
for ctl in \
  '5l|proxy_pass http://$fe_gateway:8080$request_uri;|the look location proxying (its no-store would then cover gateway bytes)' \
  '5m|add_header Cache-Control "public, max-age=300";|a second, weak Cache-Control in the look location' \
  '5n|expires 5m;|an expires directive in the look location' ; do
  IFS='|' read -r tag directive what <<< "${ctl}"
  mconf="$(stage_look_with "${tag}" "${directive}")"; MRC=$?
  if mut_ok "${MRC}" "${tag}"; then
    [ -n "$(conf_cache_violations "${mconf}")" ] \
      && ok "(${tag}) look-location exception bites: ${what} FAILS it" \
      || bad "(${tag}) LOOK EXCEPTION TOO WIDE: it passed ${what}"
  fi
done

# 5e) a cache knob appearing on the fe-gateway service must trip (2)
python3 - "${COMPOSE}" "${WORK}/compose-knob.yaml" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src, encoding="utf-8").read()
anchor = "  hugmesh-fe-gateway:\n"
i = s.find(anchor)
if i < 0:
    raise SystemExit("compose mutator: no hugmesh-fe-gateway service block")
j = s.find("    environment:\n", i)
if j < 0:
    raise SystemExit("compose mutator: fe-gateway has no environment: block")
k = j + len("    environment:\n")
open(dst, "w", encoding="utf-8").write(
    s[:k] + '      BFF_RESPONSE_CACHE_SECONDS: "300"\n' + s[k:])
PY
MRC=$?
if mut_ok "${MRC}" 5e; then
  if compose_cache_audit "${WORK}/compose-knob.yaml" > "${WORK}/audit-knob.tsv" 2>/dev/null; then
    knob_hits="$(audit_hits "${WORK}/audit-knob.tsv")"
    printf '%s' "${knob_hits}" | grep 'BFF_RESPONSE_CACHE_SECONDS' >/dev/null \
      && ok "(5e) compose tripwire bites: a *_CACHE_* env on the fe-gateway FAILS it" \
      || bad "(5e) COMPOSE TRIPWIRE VACUOUS: BFF_RESPONSE_CACHE_SECONDS on the fe-gateway was not flagged (hits: '${knob_hits:-none}')"
    # the mutant must not have broken discovery, or the miss above means nothing
    contains_all "$(audit_set "${WORK}/audit-knob.tsv" GW)" "${KNOWN_GW[@]}" \
      || bad "(5e) staged compose lost the gateway set — control did not isolate the env knob"
  else
    bad "(5e) staged compose failed to parse (control not exercised)"
  fi
fi

# 5f) a patcher that rewrites the trio must trip (3)
cp "${PATCHER}" "${WORK}/patcher.sh"
printf '\nsed -i "s/no-store/max-age=300/" "${STACK_SRC}/hugmesh-gateway/%s"\n' "${GW_FILTER_REL}" >> "${WORK}/patcher.sh"
[ -n "$(patcher_posture_refs "${WORK}/patcher.sh")" ] \
  && ok "(5f) patcher tripwire bites: a build-time no-store rewrite FAILS it" \
  || bad "(5f) PATCHER TRIPWIRE VACUOUS: a sed over no-store in patch-stack-src.sh was not flagged"

# 5g) synthetic source trees: POSITIVE control for (4)'s predicates, then each
#     regression shape must be caught. This runs on every machine, clone or not.
GOOD_GW="${WORK}/src-good/hugmesh-gateway"
mkdir -p "${GOOD_GW}/$(dirname "${GW_FILTER_REL}")"
cat > "${GOOD_GW}/${GW_FILTER_REL}" <<EOF
@Component
public class BffJsonNoStoreWebFilter implements WebFilter, Ordered {
    private static final String BFF_PREFIX = "/bff/";
    static final String CACHE_CONTROL_VALUE = "${TRIO}";
}
EOF
[ -z "$(gateway_src_problems "${GOOD_GW}")" ] \
  && ok "(5g) gateway source pin passes a tree carrying the filter (positive control)" \
  || bad "(5g) gateway source pin FAILS a correct tree: $(gateway_src_problems "${GOOD_GW}" | tr '\n' ';') — the predicate is broken, (4) would go red on a good clone"
WEAK_GW="${WORK}/src-weak/hugmesh-gateway"
mkdir -p "${WEAK_GW}/$(dirname "${GW_FILTER_REL}")"
sed 's/no-cache, no-store, max-age=0, must-revalidate/private, max-age=300/' \
  "${GOOD_GW}/${GW_FILTER_REL}" > "${WEAK_GW}/${GW_FILTER_REL}"
grep -q 'private, max-age=300' "${WEAK_GW}/${GW_FILTER_REL}" \
  || bad "(5g) MUTATOR DID NOT LAND (trio not weakened) — control NOT exercised"
[ -n "$(gateway_src_problems "${WEAK_GW}")" ] \
  && ok "(5g) gateway source pin bites: a weakened trio FAILS it" \
  || bad "(5g) GATEWAY SOURCE PIN VACUOUS: it passed a filter forcing private, max-age=300"
GONE_GW="${WORK}/src-gone/hugmesh-gateway"
mkdir -p "${GONE_GW}/src/main/java"
[ -n "$(gateway_src_problems "${GONE_GW}")" ] \
  && ok "(5g) gateway source pin bites: a tree WITHOUT the filter FAILS it" \
  || bad "(5g) GATEWAY SOURCE PIN VACUOUS: it passed a tree with no BffJsonNoStoreWebFilter at all"

GOOD_UB="${WORK}/src-good/hugmesh-user-bff-api"
mkdir -p "${GOOD_UB}/${UBFF_SRC_REL}/profile" "${GOOD_UB}/${UBFF_SRC_REL}/character"
printf 'class ProfileController { x.cacheControl(CacheControl.noStore()); }\n' \
  > "${GOOD_UB}/${UBFF_SRC_REL}/profile/ProfileController.java"
printf 'class StickerController { x.cacheControl(CacheControl.noStore()); }\n' \
  > "${GOOD_UB}/${UBFF_SRC_REL}/character/StickerController.java"
[ -z "$(userbff_src_problems "${GOOD_UB}")" ] \
  && ok "(5g) user-bff source pin passes a tree with both noStore() serves (positive control)" \
  || bad "(5g) user-bff source pin FAILS a correct tree: $(userbff_src_problems "${GOOD_UB}" | tr '\n' ';')"
BAD_UB="${WORK}/src-bad/hugmesh-user-bff-api"
mkdir -p "${BAD_UB}/${UBFF_SRC_REL}/profile" "${BAD_UB}/${UBFF_SRC_REL}/character"
cp "${GOOD_UB}/${UBFF_SRC_REL}/character/StickerController.java" "${BAD_UB}/${UBFF_SRC_REL}/character/"
sed 's/CacheControl\.noStore()/CacheControl.maxAge(300, java.util.concurrent.TimeUnit.SECONDS)/' \
  "${GOOD_UB}/${UBFF_SRC_REL}/profile/ProfileController.java" \
  > "${BAD_UB}/${UBFF_SRC_REL}/profile/ProfileController.java"
grep -q 'maxAge(300' "${BAD_UB}/${UBFF_SRC_REL}/profile/ProfileController.java" \
  || bad "(5g) MUTATOR DID NOT LAND (noStore not replaced) — control NOT exercised"
[ -n "$(userbff_src_problems "${BAD_UB}")" ] \
  && ok "(5g) user-bff source pin bites: an avatar serve back on maxAge FAILS it" \
  || bad "(5g) USER-BFF SOURCE PIN VACUOUS: it passed a ProfileController serving max-age again"

# 5h) a PINNED knob at the WRONG value must still trip (2). The pin is a value
#     pin, not a name allowlist: if it tolerated any value, adding the knob would
#     have DISARMED this tripwire for that name forever.
python3 - "${COMPOSE}" "${WORK}/compose-wrongval.yaml" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src, encoding="utf-8").read()
old = '      HUGMESH_GATEWAY_BFF_EXCHANGE_CACHE_TTL_MS: "0"\n'
new = '      HUGMESH_GATEWAY_BFF_EXCHANGE_CACHE_TTL_MS: "5000"\n'
if old not in s:
    raise SystemExit("compose mutator: the pinned TTL knob is not present at 0")
open(dst, "w", encoding="utf-8").write(s.replace(old, new, 1))
PY
MRC=$?
if mut_ok "${MRC}" 5h; then
  if compose_cache_audit "${WORK}/compose-wrongval.yaml" > "${WORK}/audit-wrongval.tsv" 2>/dev/null; then
    wv_unpinned=""
    while IFS="$(printf '\t')" read -r _tag svc envname envval; do
      [ -n "${svc:-}" ] || continue
      knob_is_pinned "${svc}" "${envname}" "${envval}" || wv_unpinned="${wv_unpinned}${svc}:${envname}=${envval} "
    done <<EOF
$(audit_hits "${WORK}/audit-wrongval.tsv")
EOF
    case "${wv_unpinned}" in
      *HUGMESH_GATEWAY_BFF_EXCHANGE_CACHE_TTL_MS=5000*)
        ok "(5h) value pin bites: the pinned knob at 5000 is flagged as UNPINNED" ;;
      *)
        bad "(5h) VALUE PIN VACUOUS: the pinned knob at 5000 was tolerated (unpinned set: '${wv_unpinned:-none}') — the pin is behaving as a name allowlist" ;;
    esac
  else
    bad "(5h) staged compose failed to parse (control not exercised)"
  fi
fi

# 5i) a PINNED knob that DISAPPEARS must trip the stale-pin assertion, or a pin
#     could outlive its knob and this tripwire would be quietly watching nothing.
python3 - "${COMPOSE}" "${WORK}/compose-nopin.yaml" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
s = open(src, encoding="utf-8").read()
old = '      HUGMESH_GATEWAY_BFF_EXCHANGE_CACHE_TTL_MS: "0"\n'
if old not in s:
    raise SystemExit("compose mutator: the pinned TTL knob is not present at 0")
open(dst, "w", encoding="utf-8").write(s.replace(old, "", 1))
PY
MRC=$?
if mut_ok "${MRC}" 5i; then
  if compose_cache_audit "${WORK}/compose-nopin.yaml" > "${WORK}/audit-nopin.tsv" 2>/dev/null; then
    np_matched=0
    while IFS="$(printf '\t')" read -r _tag svc envname envval; do
      [ -n "${svc:-}" ] || continue
      knob_is_pinned "${svc}" "${envname}" "${envval}" && np_matched=$((np_matched+1))
    done <<EOF
$(audit_hits "${WORK}/audit-nopin.tsv")
EOF
    [ "${np_matched}" -lt "${#PINNED_KNOBS[@]}" ] \
      && ok "(5i) stale-pin assertion bites: with the knob removed only ${np_matched}/${#PINNED_KNOBS[@]} pins match" \
      || bad "(5i) STALE-PIN ASSERTION VACUOUS: ${np_matched}/${#PINNED_KNOBS[@]} pins still matched after the knob was deleted"
  else
    bad "(5i) staged compose failed to parse (control not exercised)"
  fi
fi

# ── the tally itself has to be trustworthy ────────────────────────────────────
# `set -uo pipefail` WITHOUT `-e` is deliberate (one red assertion must not hide
# the rest), so a section that stops RUNNING stops being COUNTED. State the floor
# and enforce it. MIN_CHECKS is the count with NO ${STACK_SRC} clone tree present
# (the CI lint image); each present tree adds one assertion in (4), hence a floor
# and not an equality. Adding assertions? Raise it. Removing one? Lower it ON
# PURPOSE, in the same commit.
# 23 -> 27 on 2026-09-16 (hugmesh-generator#398): the deliberate cache-knob pin
# added four assertions with no clone tree — one per matched PINNED_KNOBS entry,
# the stale-pin check, and controls (5h) and (5i). Measured, not estimated: this
# file on the parent commit reported "23 passed, 0 failed" and reports 27 here.
MIN_CHECKS=27
total=$(( P + F ))
if [ "${total}" -lt "${MIN_CHECKS}" ]; then
  bad "only ${total} assertions ran, but this file declares a floor of ${MIN_CHECKS} — checks stopped running rather than failing, so the count above means nothing. Find what exited early (or lower MIN_CHECKS deliberately if the removal was intended)."
fi

echo "== RESULT: ${P} passed, ${F} failed =="
[ "${F}" -eq 0 ]
